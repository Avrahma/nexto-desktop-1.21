import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bett_box/common/app_api.dart';
import 'package:bett_box/common/app_subscription_guard.dart';
import 'package:bett_box/common/common.dart';
import 'package:bett_box/models/models.dart';
import 'package:bett_box/providers/providers.dart';
import 'package:bett_box/state.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';

/// 账号订阅导入结果。
class AppImportResult {
  const AppImportResult._({
    required this.ok,
    required this.noSubscription,
    this.message,
  });

  /// 导入（或复用已有配置）成功。
  const AppImportResult.success()
    : this._(ok: true, noSubscription: false);

  /// 账号当前没有任何可用订阅链接（未购买 / 全部失效），不是错误。
  const AppImportResult.empty()
    : this._(ok: false, noSubscription: true);

  /// 有订阅链接但导入失败，[message] 可直接展示给用户。
  const AppImportResult.failed(String message)
    : this._(ok: false, noSubscription: false, message: message);

  final bool ok;
  final bool noSubscription;
  final String? message;
}

/// 把账号当前套餐对应的订阅链接导入为本地配置并启用。
///
/// 设计目标是「可诊断、可自愈」：
/// 1. 账号数据里没有订阅时先主动刷新一次账号数据；
/// 2. 逐个尝试账号下所有有效链接（primary 优先，其次未过期、到期时间靠后）；
/// 3. 已有同链接配置时直接复用并启用，不重复下载；
/// 4. 常规下载失败后改用强制直连（绕过代理）再试一次；
/// 5. 内核校验失败时退化为不校验导入，避免节点过期字段导致整条链路失败；
/// 6. 失败时返回可读原因（含 HTTP 状态码），供界面提示与用户反馈。
class AppSubscriptionImporter {
  const AppSubscriptionImporter._();

  static const Duration _readyTimeout = Duration(seconds: 8);

  /// 单次订阅下载的硬上限：连接 5s + 接收 10s，再加握手余量。
  static const Duration _attemptTimeout = Duration(seconds: 12);

  /// 单条线路激活内核的上限。
  static const Duration _activateTimeout = Duration(seconds: 15);

  /// 下发阶段提示文案（空字符串表示当前没有下发任务）。
  ///
  /// 只在 [importAll] 的 `reportStage` 为 true 时更新：首页开始按钮区域会
  /// 监听该值，把「检查或添加配置 / 服务已就绪」替换成「正在下载配置 1/2…」
  /// 这类阶段文案，让用户知道程序在做什么，而不是干等一个转圈。
  /// 该状态只影响展示，不参与任何下发逻辑。
  static final ValueNotifier<String> stage = ValueNotifier<String>('');

  static Timer? _stageClearTimer;

  static void _setStage(String text) {
    _stageClearTimer?.cancel();
    _stageClearTimer = null;
    if (stage.value == text) {
      return;
    }
    stage.value = text;
  }

  /// 结果文案保留一小段时间再清空，避免刚显示就被抹掉。
  static void _setStageThenClear(String text, Duration hold) {
    _setStage(text);
    _stageClearTimer?.cancel();
    _stageClearTimer = Timer(hold, () {
      _stageClearTimer = null;
      stage.value = '';
    });
  }

  /// 等待主控制器初始化，避免导入的配置被启动流程覆盖。
  static Future<void> _waitAppReady() async {
    final deadline = DateTime.now().add(_readyTimeout);
    while (DateTime.now().isBefore(deadline)) {
      try {
        if (globalState.appController.ref.read(initProvider)) {
          return;
        }
      } catch (_) {
        // 控制器尚未就绪，继续等待。
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  /// 账户归属标识：优先邮箱，缺失时退化为账户 ID。
  static String? _ownerKey() {
    final data = AppAuth.instance.account;
    if (data == null) {
      return null;
    }
    final email = data.account.email.trim();
    if (email.isNotEmpty) {
      return email;
    }
    if (data.account.id > 0) {
      return 'id:${data.account.id}';
    }
    return null;
  }

  /// 账号下可尝试的订阅，primary 优先，其余未过期优先、到期时间靠后优先。
  static List<AppSubscription> _candidates() {
    final data = AppAuth.instance.account;
    if (data == null) {
      return const [];
    }
    final result = <AppSubscription>[];
    final seen = <String>{};
    void push(AppSubscription? item) {
      final url = item?.subUrl.trim() ?? '';
      if (item == null || url.isEmpty || !seen.add(url)) {
        return;
      }
      result.add(item);
    }

    push(data.primary);
    final rest = data.subscriptions.toList()
      ..sort((a, b) {
        final expiredCompare = (a.expired ? 1 : 0).compareTo(b.expired ? 1 : 0);
        if (expiredCompare != 0) {
          return expiredCompare;
        }
        return b.daysLeft.compareTo(a.daysLeft);
      });
    for (final item in rest) {
      push(item);
    }
    return result;
  }

  /// 强制直连下载订阅内容，绕开可能尚未就绪的内核代理。
  ///
  /// 默认校验 TLS；仅当订阅源证书不完整（自签/缺中间证书）导致握手失败时，
  /// 才降级为不校验证书的客户端，保持与历史版本一致的可用性。
  static Future<Uint8List> _downloadDirect(String url) async {
    // 下载目标跟随当前入口，避免入口已切换而下载仍死绑旧域名。
    final target = _followEntry(url);
    Response<List<int>> response;
    try {
      response = await _directDio(insecure: false)
          .get<List<int>>(
            target,
            options: Options(responseType: ResponseType.bytes),
          )
          .timeout(_attemptTimeout);
    } on DioException catch (e) {
      if (e.error is! HandshakeException) rethrow;
      commonPrint.warn(
        'Subscription TLS verification failed, retrying insecure: $target',
      );
      response = await _directDio(insecure: true)
          .get<List<int>>(
            target,
            options: Options(responseType: ResponseType.bytes),
          )
          .timeout(_attemptTimeout);
    }
    final data = response.data;
    if (data == null || data.isEmpty) {
      throw const FormatException('订阅内容为空');
    }
    return Uint8List.fromList(data);
  }

  /// 让订阅下载链接跟随当前入口。
  ///
  /// 服务端四个入口都用 `/share/file/` 反代订阅文件，因此切换入口后把
  /// 链接的协议与主机替换成当前入口即可，不再死绑订阅原始域名。
  /// 非 `/share/file/` 的外部订阅（用户自建链接）保持原样，不做改写。
  static String _followEntry(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.path.startsWith('/share/file/')) {
      return url;
    }
    final base = Uri.tryParse(AppAuth.instance.baseUrl);
    if (base == null || base.host.isEmpty || base.host == uri.host) {
      return url;
    }
    final query = uri.hasQuery ? '?${uri.query}' : '';
    return '${base.scheme}://${base.authority}${uri.path}$query';
  }

  static Dio _directDio({required bool insecure}) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 10),
        followRedirects: true,
        maxRedirects: 5,
      ),
    );
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (_) => 'DIRECT';
        if (insecure) {
          client.badCertificateCallback = (_, _, _) => true;
        }
        client.connectionTimeout = const Duration(seconds: 5);
        client.userAgent = globalState.ua;
        return client;
      },
    );
    return dio;
  }

  static String _describe(Object error) {
    if (error is HandshakeException) {
      return '订阅域名 HTTPS 证书校验失败（证书过期或与域名不匹配）';
    }
    if (error is SocketException) {
      final msg = error.message.toLowerCase();
      final osError = error.osError?.message ?? '';
      if (msg.contains('failed host lookup') ||
          msg.contains('nodename') ||
          osError.contains('No address associated')) {
        return '订阅域名解析失败（DNS 查不到服务器地址），请检查网络后重试';
      }
      if (msg.contains('connection refused')) {
        return '订阅服务器拒绝连接（服务未启动或端口不通）';
      }
      if (msg.contains('timed out') || msg.contains('timeout')) {
        return '连接订阅服务器超时，请检查网络后重试';
      }
      return '无法连接订阅服务器（${osError.isEmpty ? error.message : osError}）';
    }
    if (error is FormatException) {
      final text = error.message.trim();
      return text.isEmpty ? '订阅内容格式无效' : '订阅内容无效：$text';
    }
    if (error is DioException) {
      final code = error.response?.statusCode;
      if (code == 404 || code == 410) {
        return '订阅链接已失效（HTTP $code），请在套餐中心重新获取';
      }
      if (code == 401) {
        return '订阅鉴权失败（HTTP 401）：订阅令牌已失效，请重新登录或重新获取订阅';
      }
      if (code == 403) {
        return '订阅被拒绝（HTTP 403）：账号无访问权限或设备数已超限';
      }
      if (code == 429) {
        return '下载被服务端限流（HTTP 429），请稍后点「重试」';
      }
      if (code != null) {
        return '下载订阅失败（HTTP $code），请稍后重试';
      }
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
          return '连接订阅服务器超时（5 秒无响应），请检查网络或切换入口后重试';
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          return '下载订阅超时（服务器长时间无数据），请稍后重试';
        case DioExceptionType.connectionError:
          return '无法连接订阅服务器，请检查网络后重试';
        case DioExceptionType.badCertificate:
          return '订阅域名 HTTPS 证书校验失败（证书过期或与域名不匹配）';
        default:
          break;
      }
      return '下载订阅失败：${error.message ?? error.type.name}';
    }
    final text = error.toString().replaceFirst('Exception: ', '').trim();
    if (text.isEmpty) {
      return '订阅导入失败（未知原因）';
    }
    return text.length > 120 ? '${text.substring(0, 120)}…' : text;
  }

  /// 执行一次导入。无论成功失败都不会抛出异常。
  static Future<AppImportResult> import({bool activate = true}) async {
    if (!AppAuth.instance.loggedIn) {
      return const AppImportResult.empty();
    }
    await _waitAppReady();
    if (!AppAuth.instance.loggedIn) {
      return const AppImportResult.empty();
    }
    final owner = _ownerKey();
    if (owner == null) {
      return const AppImportResult.empty();
    }
    var candidates = _candidates();
    if (candidates.isEmpty) {
      try {
        await AppAuth.instance.refresh();
      } catch (_) {
        // 刷新失败继续用本地数据判断。
      }
      if (!AppAuth.instance.loggedIn) {
        return const AppImportResult.empty();
      }
      candidates = _candidates();
    }
    if (candidates.isEmpty) {
      return const AppImportResult.empty();
    }
    final errors = <String>[];
    for (final sub in candidates) {
      if (!AppAuth.instance.loggedIn) {
        return const AppImportResult.empty();
      }
      final url = sub.subUrl.trim();
      // 已存在同一链接的配置：直接启用，避免重复下载。
      Profile? existing;
      for (final item in globalState.config.profiles) {
        if (item.url.trim() == url) {
          existing = item;
          break;
        }
      }
      if (existing != null) {
        try {
          await globalState.appController.addProfileWithActivate(
            existing,
            activate: activate,
          );
          await AppSubscriptionGuard.instance.recordOwner(existing.id, owner);
          return const AppImportResult.success();
        } catch (e) {
          errors.add(_describe(e));
          continue;
        }
      }
      final label = sub.planName.trim().isEmpty ? '我的订阅' : sub.planName.trim();
      // 先走内核/系统代理下载；失败后退化为强制直连下载。
      for (final mode in const ['normal', 'direct']) {
        for (final validate in const [true, false]) {
          try {
            final profile = Profile.normal(url: url, label: label);
            final imported = mode == 'direct'
                ? await profile.saveFile(
                    await _downloadDirect(url),
                    validate: validate,
                  )
                : await profile.update(validate: validate);
            await globalState.appController.addProfileWithActivate(
              imported,
              activate: activate,
            );
            final added = globalState.config.profiles.any(
              (item) => item.id == imported.id || item.url.trim() == url,
            );
            if (!added) {
              throw StateError('配置保存失败');
            }
            await AppSubscriptionGuard.instance.recordOwner(
              imported.id,
              owner,
            );
            return const AppImportResult.success();
          } catch (e) {
            errors.add(_describe(e));
            if (!AppAuth.instance.loggedIn) {
              return const AppImportResult.empty();
            }
          }
        }
      }
    }
    final message = errors.isEmpty ? '订阅导入失败（未知原因）' : errors.first;
    commonPrint.warn('AppSubscriptionImporter failed: $message');
    return AppImportResult.failed(message);
  }

  // ---------------------------------------------------------------------------
  // 多套餐并存：一个套餐对应一个本地配置，导入后互不覆盖。
  // ---------------------------------------------------------------------------

  /// 套餐实例 → 本地配置 ID 的映射（prefs 持久化）。
  static const String _kPlanMap = 'app_managed_profile_plans';

  static String _planKeyOf(AppSubscription sub) =>
      sub.id > 0 ? 'p${sub.id}' : 'u:${sub.subUrl.trim()}';

  static String _planLabelOf(AppSubscription sub) {
    final name = sub.planName.trim();
    if (name.isNotEmpty) {
      return name;
    }
    return sub.id > 0 ? '套餐 ${sub.id}' : '套餐';
  }

  static Future<Map<String, String>> _loadPlanMap() async {
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
      final raw = prefs?.getString(_kPlanMap) ?? '';
      if (raw.isEmpty) {
        return <String, String>{};
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map(
          (key, value) => MapEntry(key.toString(), value.toString()),
        );
      }
    } catch (e) {
      commonPrint.debug('load plan map failed: $e');
    }
    return <String, String>{};
  }

  static Future<void> _savePlanMap(Map<String, String> map) async {
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future
          .timeout(const Duration(seconds: 5), onTimeout: () => null);
      await prefs?.setString(_kPlanMap, jsonEncode(map));
    } catch (e) {
      commonPrint.debug('save plan map failed: $e');
    }
  }

  /// 账号下所有仍然可用的套餐（未过期且链接非空），primary 优先、到期时间靠后优先。
  static List<AppSubscription> activeCandidates() {
    final data = AppAuth.instance.account;
    if (data == null) {
      return const [];
    }
    final result = <AppSubscription>[];
    final seen = <String>{};
    void push(AppSubscription? item) {
      if (item == null) {
        return;
      }
      final url = item.subUrl.trim();
      if (url.isEmpty || item.expired || !seen.add(url)) {
        return;
      }
      result.add(item);
    }

    push(data.primary);
    final rest = data.subscriptions.toList()
      ..sort((a, b) {
        final expiredCompare = (a.expired ? 1 : 0).compareTo(b.expired ? 1 : 0);
        if (expiredCompare != 0) {
          return expiredCompare;
        }
        // 套餐 id 升序即购买先后顺序，保证先买的套餐优先导入与激活。
        final idCompare = _orderOf(a).compareTo(_orderOf(b));
        if (idCompare != 0) {
          return idCompare;
        }
        return b.daysLeft.compareTo(a.daysLeft);
      });
    for (final item in rest) {
      push(item);
    }
    return result;
  }

  static int _orderOf(AppSubscription sub) => sub.id > 0 ? sub.id : 1 << 30;

  /// 未过期但还没有订阅链接的套餐数量（刚开通、后台尚未生成链接）。
  static int _missingLinkCount() {
    final data = AppAuth.instance.account;
    if (data == null) {
      return 0;
    }
    var count = 0;
    void check(AppSubscription? item) {
      if (item == null) {
        return;
      }
      if (!item.expired && item.subUrl.trim().isEmpty) {
        count++;
      }
    }

    check(data.primary);
    for (final item in data.subscriptions) {
      check(item);
    }
    return count;
  }

  /// 把账号下所有有效套餐分别导入为独立配置（一个套餐一个配置）。
  ///
  /// - 已导入过的套餐按「套餐 ID → 配置 ID」映射复用，续费后订阅链接变化时
  ///   会删除旧配置并按新链接重建，避免出现同名重复配置；
  /// - 用户当前正在使用的套餐配置不会被自动切换，只有当前没有可用配置时
  ///   才会激活第一个套餐，保证「用户自由选择用哪个配置」不被启动流程覆盖；
  /// - 账号里已不存在（退订/删除）的套餐会自动清理其本地配置。
  /// 导入串行队列：登录同步、首页刷新、购买回跳可能在同一时刻触发导入，
  /// 并发下载与并发切换配置会让内核反复重启、界面长时间无响应（表现为卡死），
  /// 因此这里把所有导入请求排队串行执行。
  static Future<void> _chain = Future<void>.value();

  /// 下发总预算：套餐越多给的时间越长，但不会无限等待。
  static Duration _budgetFor(int plans) {
    if (plans >= 5) {
      return const Duration(seconds: 60);
    }
    if (plans >= 3) {
      return const Duration(seconds: 45);
    }
    return const Duration(seconds: 30);
  }

  /// 账号下有效订阅链接数量（用于估算下发预算，首次登录时本地还没有配置）。
  static int _planCount() {
    final data = AppAuth.instance.account;
    if (data == null) {
      return 0;
    }
    final urls = <String>{};
    void add(AppSubscription? item) {
      final url = item?.subUrl.trim() ?? '';
      if (item != null && url.isNotEmpty) {
        urls.add(url);
      }
    }

    add(data.primary);
    for (final item in data.subscriptions) {
      add(item);
    }
    return urls.length;
  }

  static Future<AppImportResult> importAll({
    bool activate = true,
    bool forceActivate = false,
    bool reportStage = false,
  }) {
    final completer = Completer<AppImportResult>();
    // 按套餐数量分层给出总预算：1~2 条 30 秒，3~4 条 45 秒，5 条以上 60 秒。
    final budget = _budgetFor(_planCount());
    _chain = _chain.then((_) async {
      try {
        final result = await _importAllOnce(
          activate: activate,
          forceActivate: forceActivate,
          reportStage: reportStage,
        ).timeout(
          budget,
          onTimeout: () => AppImportResult.failed(
            '下发超时（${budget.inSeconds} 秒未完成）：网络或订阅服务器响应过慢，'
            '可点「切换入口」换服务器，或点「重试」',
          ),
        );
        if (reportStage) {
          _reportResult(result);
        }
        completer.complete(result);
      } catch (e, stack) {
        commonPrint.warn('AppSubscriptionImporter.importAll crashed: $e\n$stack');
        if (reportStage) {
          _setStageThenClear('下发失败：${_describe(e)}', const Duration(seconds: 8));
        }
        completer.complete(AppImportResult.failed(_describe(e)));
      }
    });
    return completer.future;
  }

  /// 把导入结果转成一句用户能看懂的结果文案，短暂停留在首页状态位。
  static void _reportResult(AppImportResult result) {
    if (result.noSubscription) {
      if (!AppAuth.instance.loggedIn) {
        // 退出登录导致的中断：直接清空，不留在首页状态位。
        _setStage('');
        return;
      }
      _setStageThenClear('账号暂无可用套餐', const Duration(seconds: 4));
      return;
    }
    if (result.ok) {
      _setStageThenClear(
        '配置已就绪，共 ${globalState.config.profiles.length} 条线路',
        const Duration(seconds: 4),
      );
      return;
    }
    _setStageThenClear(
      '下发失败：${result.message ?? '未知原因'}',
      const Duration(seconds: 8),
    );
  }

  /// 把账号下所有有效套餐分别导入为独立配置（一个套餐一个配置）。
  ///
  /// - 已导入过的套餐按「套餐 ID → 配置 ID」映射复用，续费后订阅链接变化时
  ///   会删除旧配置并按新链接重建，避免出现同名重复配置；
  /// - 导入阶段只写配置列表、不切换当前配置，全部导入完成后最多激活一次，
  ///   避免每导入一个套餐就重启一次内核导致界面卡死；
  /// - 当前还没有可用配置时优先用直连下载，不依赖尚未启动的内核代理；
  /// - 用户当前正在使用的套餐配置不会被自动切换，只有当前没有可用配置时
  ///   才会激活第一个套餐，保证「用户自由选择用哪个配置」不被启动流程覆盖；
  /// - 账号里已不存在（退订/删除）的套餐会自动清理其本地配置。
  static Future<AppImportResult> _importAllOnce({
    bool activate = true,
    bool forceActivate = false,
    bool reportStage = false,
  }) async {
    void report(String text) {
      if (reportStage) {
        _setStage(text);
      }
    }

    if (!AppAuth.instance.loggedIn) {
      return const AppImportResult.empty();
    }
    await _waitAppReady();
    if (!AppAuth.instance.loggedIn) {
      return const AppImportResult.empty();
    }
    final owner = _ownerKey();
    if (owner == null) {
      return const AppImportResult.empty();
    }
    report('正在获取订阅信息…');
    var candidates = activeCandidates();
    // 首次安装（本机还没有任何配置）或账号数据不完整时，先刷新一次账号数据：
    // 一次开通多个套餐时，本地快照可能只有部分套餐（甚至缺第一个购买的套餐），
    // 必须重新拉取完整套餐列表再导入，避免漏导入。
    final firstRun = globalState.config.profiles.isEmpty;
    if (firstRun || candidates.isEmpty || _missingLinkCount() > 0) {
      report('正在同步账号信息…');
      try {
        await AppAuth.instance.refresh();
      } catch (_) {
        // 刷新失败继续用本地数据判断。
      }
      if (!AppAuth.instance.loggedIn) {
        return const AppImportResult.empty();
      }
      candidates = activeCandidates();
    }
    if (candidates.isEmpty) {
      return const AppImportResult.empty();
    }

    final planMap = await _loadPlanMap();
    final errors = <String>[];
    var importedCount = 0;

    // 用户当前正在使用的配置：本次导入保持不切换，避免覆盖手动选择。
    // 只有当前没有任何可用配置时，才激活第一个（最早购买的）套餐线路。
    final currentId = globalState.config.currentProfileId;
    final keepCurrent =
        currentId != null &&
        globalState.config.profiles.any((item) => item.id == currentId);
    final deferActivate = activate && (forceActivate || !keepCurrent);
    Profile? activateTarget;

    // 没有可用配置时内核不会启动，此时只能直连下载；已有配置时优先走
    // 内核代理下载，失败再退化为直连。
    final hasCoreProfile =
        currentId != null &&
        globalState.config.profiles.any((item) => item.id == currentId);
    // 每个套餐最多两跳：先按首选方式校验导入，失败只再退一步
    // （已有内核配置时从内核代理退到直连，没有内核时退到不校验证书），
    // 避免单个套餐反复超时把首次下发拖到几十秒。
    final attempts = hasCoreProfile
        ? const <(String, bool)>[('normal', true), ('direct', false)]
        : const <(String, bool)>[('direct', true), ('direct', false)];

    Profile? findByUrl(String url) {
      for (final item in globalState.config.profiles) {
        if (item.url.trim() == url) {
          return item;
        }
      }
      return null;
    }

    /// 导入阶段只写配置列表，不切换当前配置（避免反复重启内核）。
    Future<void> keepProfile(Profile profile) async {
      globalState.appController.setProfile(profile);
      await AppSubscriptionGuard.instance.recordOwner(profile.id, owner);
    }

    final total = candidates.length;
    for (var index = 0; index < candidates.length; index++) {
      final sub = candidates[index];
      if (!AppAuth.instance.loggedIn) {
        return const AppImportResult.empty();
      }
      final url = sub.subUrl.trim();
      final key = _planKeyOf(sub);
      final label = _planLabelOf(sub);
      final mappedId = planMap[key];
      Profile? existing = findByUrl(url);
      if (existing == null && mappedId != null) {
        for (final item in globalState.config.profiles) {
          if (item.id == mappedId) {
            existing = item;
            break;
          }
        }
        if (existing != null && existing.url.trim() != url) {
          // 续费后订阅链接发生变化：删除旧配置，按新链接重建同套餐配置。
          try {
            await globalState.appController.deleteProfile(existing.id);
          } catch (e) {
            commonPrint.warn('replace stale plan profile failed: $e');
          }
          existing = null;
        }
      }
      if (existing != null) {
        report('正在检查配置 ${index + 1}/$total…');
        try {
          await keepProfile(existing);
          planMap[key] = existing.id;
          activateTarget ??= deferActivate ? existing : null;
          importedCount++;
          continue;
        } catch (e) {
          errors.add(_describe(e));
          continue;
        }
      }
      report('正在下载配置 ${index + 1}/$total…');
      var done = false;
      for (final (mode, validate) in attempts) {
        if (done) {
          break;
        }
        try {
          final profile = Profile.normal(url: url, label: label);
          final imported = mode == 'direct'
              ? await profile.saveFile(
                  await _downloadDirect(url),
                  validate: validate,
                )
              : await profile.update(validate: validate);
          await keepProfile(imported);
          final added = globalState.config.profiles.any(
            (item) => item.id == imported.id || item.url.trim() == url,
          );
          if (!added) {
            throw StateError('配置保存失败');
          }
          planMap[key] = imported.id;
          activateTarget ??= deferActivate ? imported : null;
          importedCount++;
          done = true;
        } catch (e) {
          errors.add(_describe(e));
          if (!AppAuth.instance.loggedIn) {
            return const AppImportResult.empty();
          }
        }
      }
    }

    // 清理账号里已不存在的套餐配置（退订 / 套餐被删除）。
    final validKeys = candidates.map(_planKeyOf).toSet();
    for (final entry in Map<String, String>.from(planMap).entries) {
      if (validKeys.contains(entry.key)) {
        continue;
      }
      planMap.remove(entry.key);
      final staleId = entry.value;
      if (!globalState.config.profiles.any((item) => item.id == staleId)) {
        continue;
      }
      try {
        await globalState.appController.deleteProfile(staleId);
      } catch (e) {
        commonPrint.warn('remove stale plan profile failed: $e');
      }
    }
    await _savePlanMap(planMap);

    // 全部导入完成后统一激活一次（只触发一次内核加载）。
    final target = activateTarget;
    var activateFailed = false;
    if (target != null) {
      report('正在启用线路…');
      try {
        await globalState.appController
            .addProfileWithActivate(target, activate: true)
            .timeout(_activateTimeout);
        await AppSubscriptionGuard.instance.recordOwner(target.id, owner);
      } catch (e) {
        commonPrint.warn('activate plan profile failed: $e');
        activateFailed = true;
        errors.add(
          e is TimeoutException
              ? '线路激活超时（15 秒无响应）：内核未在时限内启用配置，可点「切换入口」或「重试」'
              : '线路激活失败：${_describe(e)}',
        );
      }
    }

    if (importedCount > 0) {
      if (activateFailed && errors.isNotEmpty) {
        return AppImportResult.failed(errors.last);
      }
      return const AppImportResult.success();
    }
    final message = errors.isEmpty ? '订阅导入失败（未知原因）' : errors.first;
    commonPrint.warn('AppSubscriptionImporter.importAll failed: $message');
    return AppImportResult.failed(message);
  }
}
