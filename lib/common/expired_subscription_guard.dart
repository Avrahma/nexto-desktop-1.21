import 'dart:async';

import 'package:bett_box/common/app_api.dart';
import 'package:bett_box/common/app_subscription_guard.dart';
import 'package:bett_box/common/system.dart';
import 'package:bett_box/pages/shop.dart';
import 'package:bett_box/plugins/vpn.dart';
import 'package:bett_box/state.dart';
import 'package:material_ui/material_ui.dart';

/// 套餐到期的启动拦截与自动断开。
///
/// 两个动作：
/// 1. 启动拦截：套餐到期后点击「启动连接」不再拉起内核，弹窗提示
///    「当前套餐已过期」，提供「续费」「退出」。
/// 2. 到期巡检（[startWatcher]）：已处于连接状态时，套餐到期会主动断开
///    连接并提示，避免「到期后仍能一直用」。
class ExpiredSubscriptionGuard {
  const ExpiredSubscriptionGuard._();

  /// 到期巡检周期。套餐按天/按时到期，分钟级巡检足够及时。
  static const Duration _watchInterval = Duration(seconds: 30);

  /// 套餐信息刷新间隔。本地只有缓存的过期标记，连接期间长时间不刷新
  /// 会感知不到服务端侧的到期（运营手动停用、提前到期等）。
  static const Duration _refreshInterval = Duration(minutes: 10);

  static Timer? _timer;
  static DateTime? _lastRefreshAt;
  static bool _refreshing = false;
  static String _notifiedKey = '';
  static bool _handling = false;

  /// 到期时间缺失提示只弹一次。
  static bool _warnedMissingDate = false;

  /// 服务端下发的过期标记。未登录或套餐信息缺失时返回 false。
  static bool get isExpired {
    if (!AppAuth.instance.loggedIn) return false;
    final sub = AppAuth.instance.subscription;
    return sub != null && sub.expired;
  }

  /// 套餐到期时间点：优先服务端下发的精确时刻 expires_at，
  /// 只有日期（expires_on）时才按当天 23:59:59 计。
  /// 后台把到期时刻从 12:00 改成 11:00 后，这里必须跟着走精确值。
  static DateTime? get expiresAt {
    final sub = AppAuth.instance.subscription;
    if (sub == null) return null;
    final exact = _parseDateTime(sub.expiresAt);
    if (exact != null) return exact;
    final raw = sub.expiresOn.trim();
    if (raw.isEmpty) return null;
    final normalized = raw.replaceAll('/', '-');
    DateTime? parsed = DateTime.tryParse(normalized);
    parsed ??= normalized.length >= 10
        ? DateTime.tryParse(normalized.substring(0, 10))
        : null;
    if (parsed == null) return null;
    if (!normalized.contains(':')) {
      parsed = DateTime(parsed.year, parsed.month, parsed.day, 23, 59, 59);
    }
    return parsed;
  }

  static DateTime? _parseDateTime(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    final normalized = text.replaceAll('/', '-').replaceFirst(' ', 'T');
    final parsed = DateTime.tryParse(normalized);
    if (parsed == null) return null;
    return parsed.isUtc ? parsed.toLocal() : parsed;
  }

  /// 用于提示文案的到期时刻：有精确时刻显示到分钟，否则退回日期。
  static String get _expiresLabel {
    final sub = AppAuth.instance.subscription;
    if (sub == null) return '';
    final at = _parseDateTime(sub.expiresAt);
    if (at != null) {
      String two(int v) => v.toString().padLeft(2, '0');
      return '${at.year}-${two(at.month)}-${two(at.day)} '
          '${two(at.hour)}:${two(at.minute)}';
    }
    return sub.expiresOn.trim();
  }

  /// 本地兜底判定：服务端刷新滞后时，按 expires_on 也已到期。
  static bool get isExpiredLocally {
    if (!AppAuth.instance.loggedIn) return false;
    final sub = AppAuth.instance.subscription;
    if (sub == null) return false;
    // days_left < 0 表示长期有效
    if (!sub.expired && sub.daysLeft < 0) return false;
    final at = expiresAt;
    return at != null && DateTime.now().isAfter(at);
  }

  /// 是否已到期（服务端标记或本地日期兜底）。
  static bool get isExpiredNow => isExpired || isExpiredLocally;

  /// 启动到期巡检。应用启动后调用一次即可。
  static void startWatcher() {
    if (_timer != null) return;
    // 先立刻把到期时间同步给原生，保证退到后台前闹钟就已经挂上
    unawaited(syncDeadlineNow());
    _timer = Timer.periodic(_watchInterval, (_) => unawaited(_tick()));
    unawaited(_tick());
  }

  /// 同步到期时间给原生（连接建立/启动时调用），随后强制刷新一次账号信息，
  /// 后台改过的精确到期时刻能立刻落到闹钟上，不必等 10 分钟兜底刷新。
  static Future<void> syncDeadlineNow() async {
    try {
      await _pushNativeDeadline();
    } catch (_) {
      // 通道不可用时忽略
    }
    // 桌面端没有原生闹钟，这里只负责把精确到期时刻拉下来，
    // 到期断开由 [_tick] 的定时巡检完成。
    unawaited(_refreshIfNeeded(force: true));
  }

  /// 立即巡检一次（回到前台时调用，弥补后台定时器被系统挂起）。
  static void checkNow() => unawaited(_tick());

  static Future<void> _tick() async {
    if (_handling) return;
    _handling = true;
    try {
      if (!AppAuth.instance.loggedIn) {
        await _clearNativeDeadline();
        return;
      }
      // 先把到期时间推给原生（闹钟/看门狗），刷新网络放到后面，避免网络慢导致闹钟迟迟挂不上
      await _pushNativeDeadline();
      await _refreshIfNeeded();
      // 原生侧（闹钟 + VPN 运行期轮询）是否已在后台自动断开
      final autoStopped = await _syncNativeDeadline();
      final testStopped = await _consumeTestStop();
      if (testStopped) {
        await _notifySelfTestPassed();
      }
      final expired = isExpiredNow;
      if (!expired && !autoStopped) return;
      if (globalState.isStart || autoStopped) {
        // 强制停核并清空代理运行态（节点/分组），避免断开后代理页仍显示线路
        await globalState.appController.shutdownAndClearProxies();
        // 到期后清空本机订阅配置，避免配置残留导致仍可连接。
        try {
          await AppSubscriptionGuard.instance.enforce(
            email: AppAuth.instance.account?.account.email,
            allowedUrls: const <String>{},
            dropCurrentOwner: true,
          );
        } catch (_) {
          try {
            await globalState.appController.purgeAllProfiles();
          } catch (_) {}
        }
        // 停核过程中可能仍有 in-flight 的节点读取回写，稍后再清一次兜底
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 800), () {
            globalState.appController.clearProxyRuntime();
          }),
        );
      }
      // 已经续费成功就不再提示过期
      if (!expired) return;
      await _notifyAutoStopped();
    } catch (_) {
      // 巡检异常不打断主流程，下一轮继续
    } finally {
      _handling = false;
    }
  }

  /// 把到期时间同步给原生侧，返回「原生侧已在后台自动断开」标记。
  ///
  /// App 退到后台后 Dart 定时器可能被系统挂起，仅靠本类巡检无法按时断开，
  /// 原生侧用 AlarmManager 闹钟 + VPN 运行期轮询兜底。
  static Future<bool> _syncNativeDeadline() async {
    if (!system.isAndroid) return false;
    try {
      await _pushNativeDeadline();
      return await Vpn().consumeExpiryAutoStop() ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 把到期时间写入原生（原生侧据此挂闹钟 + 起看门狗）。
  ///
  /// 桌面端没有 `vpn` 原生通道实现，直接返回：调用方（[_tick]）必须能在
  /// 没有原生侧的情况下继续跑到「到期判定 + 断开」，否则 Windows/macOS
  /// 的到期看门狗会被 MissingPluginException 中断。
  static Future<void> _pushNativeDeadline() async {
    if (!system.isAndroid) return;
    final sub = AppAuth.instance.subscription;
    var millis = 0;
    // daysLeft < 0 表示长期有效，无需到期闹钟
    if (sub != null && sub.daysLeft >= 0) {
      millis = expiresAt?.millisecondsSinceEpoch ?? 0;
      // 有剩余天数却拿不到到期日：到期闹钟无从挂起，必须让用户知道
      if (millis <= 0 && !_warnedMissingDate) {
        _warnedMissingDate = true;
        unawaited(_notifyMissingExpiryDate());
      }
    }
    await Vpn().setExpiryDeadline(
      expiresAtMillis: millis,
      expired: isExpiredNow,
    );
  }

  static Future<void> _notifyMissingExpiryDate() async {
    await globalState.showMessage(
      title: '到期守护未生效',
      message: const TextSpan(
        text: '服务端没有下发到期日期，App 无法在到期时刻自动断开。\n'
            '请把这条提示截图反馈，需要服务端补下发 expires_on。',
      ),
      confirmText: '知道了',
      cancelable: false,
    );
  }

  static Future<void> _clearNativeDeadline() async {
    if (!system.isAndroid) return;
    // 连接仍在运行时不得清掉到期闹钟：登录态尚未 restore 完时清掉，
    // 会导致退到后台后既无闹钟也无到期时间，到期时刻无法断开。
    if (globalState.isStart) return;
    try {
      await Vpn().setExpiryDeadline(expiresAtMillis: 0, expired: false);
    } catch (_) {
      // 通道不可用时忽略
    }
  }

  /// 到期守护自检信息：闹钟是否挂上、看门狗是否在跑、原生是否真断过。
  static Future<String> statusText() async {
    if (!system.isAndroid) return '仅 Android 端支持';
    try {
      return await Vpn().expiryStatus() ?? '无数据';
    } catch (e) {
      return '读取失败：$e';
    }
  }

  /// 模拟 [seconds] 秒后到期，用与真实到期完全一致的链路自检后台断开。
  static Future<bool> simulateExpiry({int seconds = 60}) async {
    if (!system.isAndroid) return false;
    try {
      await Vpn().simulateExpiry(seconds: seconds);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _consumeTestStop() async {
    if (!system.isAndroid) return false;
    try {
      return await Vpn().consumeExpiryTestStop() ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _notifySelfTestPassed() async {
    await globalState.showMessage(
      title: '到期自检通过',
      message: const TextSpan(
        text: '已完成一次「到点自动断开」：闹钟/看门狗在后台把连接断开了，通知栏与 VPN 图标应已消失。',
      ),
      confirmText: '知道了',
      cancelable: false,
    );
  }

  static Future<void> _refreshIfNeeded({bool force = false}) async {
    if (_refreshing) return;
    final now = DateTime.now();
    final last = _lastRefreshAt;
    if (!force && last != null && now.difference(last) < _refreshInterval) {
      return;
    }
    _refreshing = true;
    _lastRefreshAt = now;
    try {
      await AppAuth.instance.refresh();
      // 刷新拿到的精确到期时刻要马上交给原生，否则要等下一轮巡检
      await _pushNativeDeadline();
    } catch (_) {
      // 网络失败时沿用旧值，等下一轮巡检重试
    } finally {
      _refreshing = false;
    }
  }

  /// 到期自动断开后的提示。同一套餐只提示一次，避免反复骚扰。
  static Future<void> _notifyAutoStopped() async {
    final sub = AppAuth.instance.subscription;
    final key = '${sub?.id ?? 0}|${sub?.expiresOn ?? ''}|${sub?.expiresAt ?? ''}';
    if (_notifiedKey == key) return;
    _notifiedKey = key;

    final expiresOn = _expiresLabel;
    final result = await globalState.showMessage(
      title: '当前套餐已过期',
      message: TextSpan(
        text: expiresOn.isEmpty
            ? '套餐已到期，连接已自动断开，续费后可继续使用。'
            : '套餐已于 $expiresOn 到期，连接已自动断开，续费后可继续使用。',
      ),
      cancelText: '退出',
      confirmText: '续费',
    );
    if (result == true) {
      _openShop();
    }
  }

  /// 过期则弹窗拦截。返回 true 表示本次启动已被拦下。
  static Future<bool> intercept() async {
    if (!isExpiredNow) return false;

    final expiresOn = _expiresLabel;
    final result = await globalState.showMessage(
      title: '当前套餐已过期',
      message: TextSpan(
        text: expiresOn.isEmpty
            ? '套餐已到期，续费后可继续使用。'
            : '套餐已于 $expiresOn 到期，续费后可继续使用。',
      ),
      cancelText: '退出',
      confirmText: '续费',
    );

    if (result == true) {
      _openShop();
    }
    return true;
  }

  static void _openShop() {
    final navigator = globalState.navigatorKey.currentState;
    if (navigator != null) {
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const ShopPage()),
        ),
      );
    }
  }
}
