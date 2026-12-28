import 'dart:async';

import 'package:bett_box/common/app_api.dart';
import 'package:bett_box/common/app_launch_gate.dart';
import 'package:bett_box/common/app_notice.dart';
import 'package:bett_box/common/app_subscription_guard.dart';
import 'package:bett_box/common/app_subscription_importer.dart';
import 'package:bett_box/common/app_visibility.dart';
import 'package:bett_box/common/expired_subscription_guard.dart';
import 'package:bett_box/common/common.dart';
import 'package:bett_box/common/heartbeat_service.dart';
import 'package:bett_box/models/models.dart';
import 'package:bett_box/pages/home.dart';
import 'package:bett_box/pages/login.dart';
import 'package:bett_box/pages/notice.dart';
import 'package:bett_box/pages/shop.dart';
import 'package:bett_box/providers/providers.dart';
import 'package:bett_box/state.dart';
import 'package:material_ui/material_ui.dart';

/// 应用入口闸门：未登录显示登录页，已登录进入主界面并自动同步订阅。
class AppGate extends StatefulWidget {
  const AppGate({super.key});

  @override
  State<AppGate> createState() => _AppGateState();
}

class _AppGateState extends State<AppGate> with WidgetsBindingObserver {
  bool _ready = false;
  bool _wasLoggedIn = false;
  bool _syncing = false;
  bool _syncPending = false;
  bool _refreshing = false;
  bool _expiryPrompted = false;
  String? _ownerKey;
  String _subscriptionSignature = '';
  Timer? _retryTimer;
  int _retryRound = 0;
  Timer? _emptySubTimer;
  int _emptySubRound = 0;
  final List<Timer> _resumeTimers = [];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    AppAuth.instance.addListener(_onAuthChanged);
    AppLaunchGate.retry = _retryInstall;
    unawaited(AppVisibility.instance.init());
    unawaited(_boot());
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    _emptySubTimer?.cancel();
    _planRefreshTimer?.cancel();
    for (final timer in _resumeTimers) {
      timer.cancel();
    }
    _resumeTimers.clear();
    WidgetsBinding.instance.removeObserver(this);
    AppAuth.instance.removeListener(_onAuthChanged);
    if (AppLaunchGate.retry == _retryInstall) {
      AppLaunchGate.retry = null;
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !AppAuth.instance.loggedIn) {
      return;
    }
    // 从站点购买/续费页返回时，支付结果可能尚未落库，追加几次延迟刷新。
    for (final timer in _resumeTimers) {
      timer.cancel();
    }
    _resumeTimers.clear();
    unawaited(_refreshAndSync());
    for (final seconds in const [5, 15]) {
      _resumeTimers.add(
        Timer(Duration(seconds: seconds), () {
          if (mounted && AppAuth.instance.loggedIn) {
            unawaited(_refreshAndSync());
          }
        }),
      );
    }
  }

  /// 当前账户订阅集合的指纹，用于识别套餐购买、续费、链接变更等。
  String _currentSignature() {
    final owner = _currentOwnerKey();
    if (owner == null) {
      return '';
    }
    final urls = _allowedUrls().toList()..sort();
    return '$owner|${urls.join('|')}';
  }

  Future<void> _boot() async {
    await AppAuth.instance.restore();
    // 到期巡检：连接中到期时自动断开并清空配置。
    ExpiredSubscriptionGuard.startWatcher();
    // 设备心跳：冷启动已登录立即发一次，随后前台 90s 轮询。
    HeartbeatService.instance.attach();
    if (!mounted) {
      return;
    }
    _wasLoggedIn = AppAuth.instance.loggedIn;
    _ownerKey = _currentOwnerKey();
    setState(() => _ready = true);
    if (_wasLoggedIn) {
      // 冷启动已登录：保持原有「直接进首页」体验，后台再静默同步。
      AppLaunchGate.markReady();
      _startPlanRefreshLoop();
      unawaited(_refreshAndSync());
      // 冷启动（含从后台彻底退出后重新打开）也自动弹一次公告。
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 600), () async {
          if (mounted) {
            await _showLoginNotice();
          }
        }),
      );
    } else {
      // 未登录也必须清空上一账户残留的订阅配置。
      final ids = globalState.config.profiles.map((item) => item.id).toList();
      unawaited(
        _waitAppReady().then((_) async {
          // 等待期间用户可能已登录：此时不能清理，否则会把刚导入的配置删掉。
          if (!mounted || AppAuth.instance.loggedIn) {
            return;
          }
          await AppSubscriptionGuard.instance.purgeAllOnLogout(
            profileIds: ids,
          );
        }),
      );
    }
  }

  /// 账户归属标识：优先邮箱，缺失时退化为账户 ID。
  String? _currentOwnerKey() {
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

  /// 当前账户仍有效的订阅链接集合。
  Set<String> _allowedUrls() {
    final data = AppAuth.instance.account;
    final urls = <String>{};
    if (data == null) {
      return urls;
    }
    for (final item in data.subscriptions) {
      if (item.subUrl.isNotEmpty) {
        urls.add(item.subUrl);
      }
    }
    final primary = data.primary;
    if (primary != null && primary.subUrl.isNotEmpty) {
      urls.add(primary.subUrl);
    }
    return urls;
  }

  /// 登录成功后自动弹一次公告（同一会话只弹一次，关闭后记为已读）。
  Future<void> _showLoginNotice() async {
    // 下发未完成前不弹公告，避免盖住登录页的下发进度。
    final deadline = DateTime.now().add(const Duration(minutes: 3));
    while (!AppLaunchGate.homeReady.value &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
    }
    if (!AppLaunchGate.homeReady.value) {
      return;
    }
    await AppNoticeCenter.instance.refresh();
    if (!mounted || !AppAuth.instance.loggedIn) {
      return;
    }
    final notice = AppNoticeCenter.instance.notice;
    if (notice == null || !notice.hasNotice) {
      return;
    }
    // 只有出现新公告（未读）才自动弹窗，已读公告不再打扰。
    if (!AppNoticeCenter.instance.hasUnread) {
      return;
    }
    if (!AppNoticeCenter.instance.beginAutoShow()) {
      return;
    }
    await showAppNoticeDialog(context);
    await AppNoticeCenter.instance.markRead();
  }

  void _onAuthChanged() {
    if (!mounted) {
      return;
    }
    final loggedIn = AppAuth.instance.loggedIn;
    if (loggedIn) {
      final key = _currentOwnerKey();
      final signature = _currentSignature();
      final previousOwner = _ownerKey;
      final switchedAccount =
          _wasLoggedIn &&
          previousOwner != null &&
          key != null &&
          key != previousOwner;
      final ownerChanged = !_wasLoggedIn || switchedAccount;
      final subscriptionChanged = signature != _subscriptionSignature;
      _wasLoggedIn = true;
      _ownerKey = key;
      _startPlanRefreshLoop();
      if (ownerChanged) {
        // 新登录：停在登录页等待下发完成，失败只给重试。
        AppLaunchGate.begin();
        // 每次新登录都强制弹一次最新公告，不受「已读」记录影响。
        AppNoticeCenter.instance.resetAutoShow();
        unawaited(_showLoginNotice());
      }
      if (switchedAccount) {
        // 直接切换账户（未先退出登录）：先按上一个账户清掉其配置，
        // 避免新账户登录后仍能看到上一个账户的代理线路。
        final ids = globalState.config.profiles
            .map((item) => item.id)
            .toList();
        unawaited(
          _waitAppReady().then((_) async {
            if (!mounted) {
              return;
            }
            final nowOwner = _currentOwnerKey();
            if (!AppAuth.instance.loggedIn ||
                nowOwner == null ||
                nowOwner == previousOwner) {
              // 已退出或又切回同一账户：无需按旧账户清理。
              return;
            }
            await AppSubscriptionGuard.instance.purgeAllOnLogout(
              profileIds: ids,
              previousOwner: previousOwner,
            );
          }),
        );
      }
      // 刷新过程中数据会多次变更，由刷新流程自行收敛，避免重复触发。
      if (_refreshing) {
        return;
      }
      if (ownerChanged || subscriptionChanged) {
        _subscriptionSignature = signature;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            unawaited(_refreshAndSync());
          }
        });
      }
    } else {
      AppLaunchGate.reset();
      _wasLoggedIn = false;
      _expiryPrompted = false;
      final oldOwnerKey = _ownerKey;
      _ownerKey = null;
      _subscriptionSignature = '';
      // 退出登录：清除登出前已存在的订阅配置（含手动添加），
      // 保证后续登录的未购套餐账户不会看到上一个账户的线路。
      final previousOwner = oldOwnerKey;
      final ids = globalState.config.profiles.map((item) => item.id).toList();
      unawaited(
        _waitAppReady().then((_) async {
          // 退出后若用户立刻又重新登录，延迟执行的清理必须跳过，
          // 否则会把新会话刚导入的配置删掉（表现为登录成功却没有任何线路）。
          if (!mounted || AppAuth.instance.loggedIn) {
            return;
          }
          await AppSubscriptionGuard.instance.purgeAllOnLogout(
            profileIds: ids,
            previousOwner: previousOwner,
          );
        }),
      );
      _ensureSignedOutUi();
    }
  }

  /// 退出登录后强制回到根路由并刷新界面。
  ///
  /// 桌面端窗口层级较多，退出瞬间可能仍有页面/弹窗压在栈顶，
  /// 或首页画面被快照缓存，导致界面停留在“退出登录”时的旧画面。
  void _ensureSignedOutUi() {
    if (!mounted) {
      return;
    }
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || AppAuth.instance.loggedIn) {
        return;
      }
      final navigator = globalState.navigatorKey.currentState;
      navigator?.popUntil((route) => route.isFirst);
      setState(() {});
    });
  }

  Future<void> _refreshAndSync({bool forceProfileRefresh = false}) async {
    if (_refreshing || !AppAuth.instance.loggedIn) {
      return;
    }
    _refreshing = true;
    try {
      // 先记下当前指纹，refresh 内部的 notifyListeners 不会再次触发同步。
      _subscriptionSignature = _currentSignature();
      final valid = await AppAuth.instance.refresh();
      if (!valid) {
        if (!AppLaunchGate.homeReady.value) {
          // 登录刚成功就失效：把原因留给登录页，避免又变成「无提示转圈」。
          AppAuth.instance.setLoginNotice('登录状态已失效（账号在其他设备登录或密码已变更），请重新登录');
        }
        await AppAuth.instance.logout(reason: 'profile_refresh_invalid');
        return;
      }
      if (!AppAuth.instance.loggedIn) {
        return;
      }
      _subscriptionSignature = _currentSignature();
    } finally {
      _refreshing = false;
    }
    await _syncProfile(forceProfileRefresh: forceProfileRefresh);
    if (mounted) {
      unawaited(_maybePromptExpiry());
    }
  }

  /// 订阅剩余 ≤3 天时提醒续费（每次启动最多一次，点击可直达套餐中心）。
  Future<void> _maybePromptExpiry() async {
    if (_expiryPrompted || !mounted || !AppLaunchGate.homeReady.value) {
      return;
    }
    final account = AppAuth.instance.account;
    if (account == null) {
      return;
    }
    final candidates = account.subscriptions
        .where(
          (item) =>
              !item.expired &&
              item.daysLeft >= 0 &&
              item.subUrl.trim().isNotEmpty,
        )
        .toList()
      ..sort((a, b) => a.daysLeft.compareTo(b.daysLeft));
    if (candidates.isEmpty) {
      return;
    }
    final item = candidates.first;
    if (item.daysLeft > 3) {
      return;
    }
    _expiryPrompted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        return;
      }
      final go = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.notifications_active_outlined),
              SizedBox(width: 8),
              Text('订阅即将到期'),
            ],
          ),
          content: Text(
            item.daysLeft <= 0
                ? '你的「${item.planName}」今天（${item.expiresText}）到期，续费后可继续使用。'
                : '你的「${item.planName}」还有 ${item.daysLeft} 天到期'
                      '（${item.expiresText}），建议及时续费，避免线路中断。',
            style: const TextStyle(height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('稍后'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('去续费'),
            ),
          ],
        ),
      );
      if (go == true && mounted) {
        await Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ShopPage()),
        );
      }
    });
  }

  /// 把账号当前生效的订阅导入为配置并启用，同时清除其他账户的订阅。
  Future<void> _syncProfile({bool forceProfileRefresh = false}) async {
    if (_syncing) {
      _syncPending = true;
      if (forceProfileRefresh) {
        _forceProfileRefreshPending = true;
      }
      return;
    }
    _syncing = true;
    try {
      do {
        _syncPending = false;
        bool ok;
        try {
          ok = await _syncProfileOnce(
            forceProfileRefresh: forceProfileRefresh,
          );
        } catch (e) {
          commonPrint.warn('AppGate sync failed: $e');
          ok = false;
          _lastSyncError = '下发过程出现异常：$e';
          AppLaunchGate.markFailed(_lastSyncError);
          _scheduleRetry();
        }
        if (ok) {
          _retryRound = 0;
          _retryTimer?.cancel();
        }
      } while (_syncPending);
      // 本轮结束仍未就绪且没有具体原因：给出兜底文案，避免停留无反馈。
      if (!AppLaunchGate.homeReady.value &&
          AppLaunchGate.error.value == null) {
        AppLaunchGate.markFailed(
          _lastSyncError ?? '配置下发未完成（未获取到可用配置），请点「重试」',
        );
      }
    } finally {
      _syncing = false;
      _scheduleImportVerify();
    }
  }

  int _verifyRound = 0;

  /// 导入后复核：退出登录时排队的延迟清理可能晚于新会话的导入执行，
  /// 导致「登录成功却没有任何线路」。这里延迟复核并少量补导一次。
  void _scheduleImportVerify() {
    if (!AppAuth.instance.loggedIn) {
      return;
    }
    final url = AppAuth.instance.subscription?.subUrl.trim() ?? '';
    if (url.isEmpty) {
      return;
    }
    unawaited(() async {
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
      final still = globalState.config.profiles.any(
        (item) => item.url.trim() == url,
      );
      if (still) {
        _verifyRound = 0;
        return;
      }
      if (_verifyRound >= 3) {
        commonPrint.warn('AppGate profile missing after sync, give up re-import');
        return;
      }
      _verifyRound++;
      commonPrint.warn(
        'AppGate profile missing after sync, re-import $_verifyRound',
      );
      await _syncProfile(forceProfileRefresh: true);
    }());
  }

  /// 执行一次完整同步，返回是否无需再重试。
  Future<bool> _syncProfileOnce({bool forceProfileRefresh = false}) async {
    await _waitAppReady();
    if (!AppAuth.instance.loggedIn) {
      return true;
    }
    final owner = _currentOwnerKey();
    final allowedUrls = _allowedUrls();
    if (owner == null) {
      return true;
    }
    // 先做账户隔离：删除不属于当前账户的订阅配置；隔离失败不应阻塞导入。
    final sub = AppAuth.instance.subscription;
    // 已过期订阅不算有效订阅：过期用户应能进入首页购买/续费，而不是卡在下发失败。
    final hasSubscription =
        sub != null && sub.subUrl.trim().isNotEmpty && !sub.expired;
    try {
      await AppSubscriptionGuard.instance.enforce(
        email: owner,
        allowedUrls: allowedUrls,
        // 账号数据里没有订阅时（多为离线快照），保留本账户已导入的配置。
        dropCurrentOwner: hasSubscription,
      );
    } catch (e) {
      commonPrint.warn('AppGate enforce failed: $e');
    }
    if (!AppAuth.instance.loggedIn || _currentOwnerKey() != owner) {
      return true;
    }
    if (!hasSubscription) {
      // 账号没有任何有效套餐（未购买 / 全部过期）：清空本机全部配置，
      // 避免未购买账户沿用上一个账户或历史遗留的线路节点。
      final account = AppAuth.instance.account;
      final noValidSub =
          account != null &&
          account.subscriptions.every(
            (item) => item.expired || item.subUrl.trim().isEmpty,
          );
      if (noValidSub) {
        try {
          await AppSubscriptionGuard.instance.purgeAllOnLogout();
        } catch (e) {
          commonPrint.warn('AppGate purge on empty sub failed: $e');
        }
        // 没有任何可下发内容：视为已完成，放行进入首页（购买入口在首页）。
        AppLaunchGate.markReady();
      } else {
        // 账号数据里没有 primary，但订阅列表里可能还有可用链接：直接尝试导入，
        // 避免「账户有套餐却没有任何线路」。
        final imported = await AppSubscriptionImporter.importAll(
          reportStage: true,
        );
        if (imported.ok) {
          _emptySubTimer?.cancel();
          _emptySubRound = 0;
          AppLaunchGate.markReady();
          return true;
        }
        if (!imported.noSubscription) {
          _lastSyncError = imported.message;
          _notifyImportFailure(imported.message);
          AppLaunchGate.markFailed(imported.message);
          _scheduleRetry();
          return false;
        }
      }
      // 冷启动时首个刷新请求可能因网络未就绪失败，稍后重新拉取账号数据。
      _scheduleEmptySubRetry();
      AppLaunchGate.markReady();
      return true;
    }
    final url = sub.subUrl.trim();
    // 首次安装（本机还没有任何配置）时，importAll 已经完成了完整下载，
    // 不必再紧接着刷新一次，避免启动阶段重复下载造成长时间等待。
    final hadProfiles = globalState.config.profiles.isNotEmpty;
    // 账号下所有有效套餐分别导入为独立配置（一个套餐一个配置），
    // 已在使用的套餐配置不会被自动切换，用户可在「配置」中自行切换。
    final imported = await AppSubscriptionImporter.importAll(
      activate: true,
      reportStage: true,
    );
    if (imported.ok) {
      _emptySubTimer?.cancel();
      _emptySubRound = 0;
      if (!hadProfiles) {
        _forceProfileRefreshPending = false;
        AppLaunchGate.markReady();
        return true;
      }
      Profile? primaryProfile;
      for (final item in globalState.config.profiles) {
        if (item.url.trim() == url) {
          primaryProfile = item;
          break;
        }
      }
      if (primaryProfile == null) {
        _forceProfileRefreshPending = false;
        AppLaunchGate.markReady();
        return true;
      }
      // 已购套餐用户：每次冷启动强制更新一次，运行期每 2 小时更新一次。
      final force = _forceProfileRefreshPending || forceProfileRefresh;
      _forceProfileRefreshPending = false;
      unawaited(_autoRefreshPlanProfile(primaryProfile, force: force));
      AppLaunchGate.markReady();
      return true;
    }
    commonPrint.warn('AppGate sync profile failed: ${imported.message}');
    _lastSyncError = imported.message;
    _notifyImportFailure(imported.message);
    AppLaunchGate.markFailed(imported.message);
    _scheduleRetry();
    return false;
  }

  bool _importFailureNotified = false;

  /// 最近一次下发失败原因，供登录页展示。
  String? _lastSyncError;

  /// 登录页「重试」：重置退避与提示状态后重新下发一次。
  Future<void> _retryInstall() async {
    if (!AppAuth.instance.loggedIn) {
      return;
    }
    _importFailureNotified = false;
    _lastSyncError = null;
    _retryRound = 0;
    _retryTimer?.cancel();
    _emptySubRound = 0;
    _emptySubTimer?.cancel();
    await _refreshAndSync(forceProfileRefresh: true);
    if (!mounted || !AppAuth.instance.loggedIn) {
      return;
    }
    // 仍然未就绪且没有任何错误文案：给出兜底原因，避免页面空白等待。
    if (!AppLaunchGate.homeReady.value && AppLaunchGate.error.value == null) {
      AppLaunchGate.markFailed(_lastSyncError ?? '配置下发未完成，请点「重试」');
    }
  }

  /// 订阅导入失败时给一次明确提示，避免「登录成功却没有任何线路」且无反馈。
  void _notifyImportFailure(String? message) {
    if (_importFailureNotified) {
      return;
    }
    _importFailureNotified = true;
    // 下发等待页会直接展示失败原因，不再叠加 toast。
    if (!AppLaunchGate.homeReady.value) {
      return;
    }
    final detail = (message ?? '').trim();
    final text = detail.isEmpty
        ? '订阅导入失败，请在首页「账户」卡片点右侧下载按钮重试'
        : '订阅导入失败：$detail';
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
      globalState.showNotifier(text);
    });
  }

  /// 订阅自动刷新策略：每次重新打开软件强制更新一次；平时运行中每 2 小时
  /// 更新一次（后台返回同样按 2 小时节流），避免触发上游风控。
  static const Duration _planRefreshInterval = Duration(hours: 2);
  static const Duration _planRefreshRetryDelay = Duration(minutes: 5);
  static const String _kPlanRefreshTs = 'app_plan_profile_last_refresh_ts';
  static const String _kPlanRefreshUrl = 'app_plan_profile_last_refresh_url';

  int? _planRefreshTs;
  String? _planRefreshUrl;
  DateTime? _planRefreshBlockedUntil;
  bool _planRefreshInFlight = false;

  /// 冷启动首次同步必须强制刷新配置（每次重新打开软件都更新一次）。
  bool _forceProfileRefreshPending = true;
  Timer? _planRefreshTimer;

  /// 运行期每 2 小时自动更新一次订阅配置。
  void _startPlanRefreshLoop() {
    _planRefreshTimer?.cancel();
    _planRefreshTimer = Timer.periodic(_planRefreshInterval, (_) {
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
      unawaited(_refreshAndSync(forceProfileRefresh: true));
    });
  }

  /// 已购套餐账户自动刷新配置内容（节点/规则变更带来生效）。
  Future<void> _autoRefreshPlanProfile(
    Profile profile, {
    required bool force,
  }) async {
    if (!AppAuth.instance.loggedIn || _planRefreshInFlight) {
      return;
    }
    final sub = AppAuth.instance.subscription;
    if (sub == null || sub.expired || sub.subUrl.trim().isEmpty) {
      return;
    }
    final url = sub.subUrl.trim();
    if (!await _shouldAutoRefreshProfile(url, force: force)) {
      return;
    }
    _planRefreshInFlight = true;
    final owner = _currentOwnerKey();
    try {
      await globalState.appController.updateProfile(
        profile,
        applyUnchanged: false,
      );
      await _recordPlanRefresh(url);
    } catch (e) {
      commonPrint.warn('AppGate auto refresh profile failed: $e');
      _planRefreshBlockedUntil = DateTime.now().add(_planRefreshRetryDelay);
      return;
    } finally {
      _planRefreshInFlight = false;
    }
    if (!AppAuth.instance.loggedIn || _currentOwnerKey() != owner) {
      return;
    }
    // 保留原配置名称，避免被订阅文件名覆盖。
    final label = profile.label;
    if (label == null || label.trim().isEmpty) {
      return;
    }
    for (final item in globalState.config.profiles) {
      if (item.id == profile.id && item.label != label) {
        globalState.appController.setProfile(item.copyWith(label: label));
        break;
      }
    }
  }

  /// 是否允许本次自动刷新：非强制刷新时同一订阅 [_planRefreshInterval] 内
  /// 只拉一次；失败后 [_planRefreshRetryDelay] 内不再重试。
  Future<bool> _shouldAutoRefreshProfile(
    String url, {
    required bool force,
  }) async {
    final now = DateTime.now();
    final blockedUntil = _planRefreshBlockedUntil;
    if (blockedUntil != null && now.isBefore(blockedUntil)) {
      return false;
    }
    if (_planRefreshTs == null) {
      try {
        final prefs = await preferences.sharedPreferencesCompleter.future;
        _planRefreshTs = prefs?.getInt(_kPlanRefreshTs);
        _planRefreshUrl = prefs?.getString(_kPlanRefreshUrl);
      } catch (_) {
        // 读取失败时按未刷新处理。
      }
    }
    final ts = _planRefreshTs;
    if (!force && ts != null && _planRefreshUrl == url) {
      final last = DateTime.fromMillisecondsSinceEpoch(ts);
      if (now.difference(last) < _planRefreshInterval) {
        return false;
      }
    }
    return true;
  }

  Future<void> _recordPlanRefresh(String url) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    _planRefreshTs = ts;
    _planRefreshUrl = url;
    _planRefreshBlockedUntil = null;
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      await prefs?.setInt(_kPlanRefreshTs, ts);
      await prefs?.setString(_kPlanRefreshUrl, url);
    } catch (_) {
      // 忽略持久化失败。
    }
  }

  /// 导入失败（如订阅尚未生成、网络抖动）时稍后重试。
  void _scheduleRetry() {
    // 只做两轮短间隔自动重试（合计约 16 秒）。再拖下去用户只看到转圈，
    // 不如尽早停在失败页，由用户选择「重试」或「切换入口」。
    if (_retryRound >= 2) {
      return;
    }
    _retryRound++;
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 8), () {
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
      unawaited(_syncProfile());
    });
  }

  /// 账号数据里暂时没有可用订阅时，重新拉取账号数据（应对冷启动网络未就绪）。
  void _scheduleEmptySubRetry() {
    if (_emptySubRound >= 4) {
      return;
    }
    _emptySubRound++;
    _emptySubTimer?.cancel();
    _emptySubTimer = Timer(Duration(seconds: 8 * _emptySubRound), () {
      if (!mounted || !AppAuth.instance.loggedIn) {
        return;
      }
      unawaited(_refreshAndSync());
    });
  }

  /// 等待主控制器完成初始化，避免新增的配置被启动流程覆盖。
  Future<void> _waitAppReady() async {
    for (var attempt = 0; attempt < 900; attempt++) {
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

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([AppAuth.instance, AppLaunchGate.homeReady]),
      builder: (context, _) {
        if (!_ready) {
          return const _GateSplash();
        }
        if (!AppAuth.instance.loggedIn) {
          return const LoginPage();
        }
        // 登录成功但账号配置尚未下发完成：留在登录页显示过程，
        // 不允许提前进入首页，失败时由登录页给出原因和重试。
        if (!AppLaunchGate.homeReady.value) {
          return const LoginPage();
        }
        // 桌面端不使用路由快照：窗口层级与快照缓存会让退出/切换时
        // 残留旧画面，直接返回真实页面可确保状态即时刷新。
        if (system.isDesktop) {
          return const HomePage();
        }
        return const RouteSnapshot(child: HomePage());
      },
    );
  }
}

class _GateSplash extends StatelessWidget {
  const _GateSplash();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(18),
              ),
              child: AppIcon(
                Icons.shield_outlined,
                size: 34,
                color: colorScheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 18),
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ],
        ),
      ),
    );
  }
}
