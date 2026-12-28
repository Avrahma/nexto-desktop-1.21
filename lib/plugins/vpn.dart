import 'package:bett_box/common/system.dart';
import 'package:flutter/services.dart';
import 'package:bett_box/models/models.dart';
import 'package:bett_box/plugins/service.dart';
import 'package:flutter/foundation.dart';

abstract mixin class VpnListener {
  void onDnsChanged(String dns) {}

  void onScreenStateChanged(bool isOn) {}

  void onNetworkChanged(bool defaultChanged) {}
}

/// 1.20.6 兼容层。
///
/// 新版本的 VPN 控制已收敛到 [Service]（method channel `service`），
/// 这里把定制层用到的 Vpn 接口转发过去，保证登录闸门、到期守护等逻辑可用。
/// 到期闹钟、模拟到期属于 1.19.x 原生定制，暂未移植到 1.20.6 原生侧，
/// 相应方法返回安全的空值，由 Dart 侧的到期守卫兜底。
class Vpn {
  static final Vpn _instance = Vpn._internal();

  /// 到期原生守卫（1.19.x 的 Kotlin 闹钟/看门狗，已移植到 1.20.6）
  static const MethodChannel _expiryChannel = MethodChannel('appshub/expiry');

  Vpn._internal();

  factory Vpn() => _instance;

  final ObserverList<VpnListener> _listeners = ObserverList<VpnListener>();

  Future<bool?> start(AndroidVpnOptions options) async => service?.startVpn();

  Future<bool?> stop() async => service?.stopVpn();

  Future<bool?> setExpiryDeadline({
    required int expiresAtMillis,
    required bool expired,
  }) async {
    try {
      return await _expiryChannel.invokeMethod<bool>('setExpiryDeadline', {
        'expiresAt': expiresAtMillis,
        'expired': expired,
      });
    } catch (_) {
      return false;
    }
  }

  Future<bool?> consumeExpiryAutoStop() async {
    try {
      return await _expiryChannel.invokeMethod<bool>('consumeExpiryAutoStop');
    } catch (_) {
      return false;
    }
  }

  Future<String?> expiryStatus() async {
    try {
      return await _expiryChannel.invokeMethod<String>('expiryStatus');
    } catch (_) {
      return '原生到期守卫不可用';
    }
  }

  Future<bool?> simulateExpiry({int seconds = 60}) async {
    try {
      return await _expiryChannel.invokeMethod<bool>('simulateExpiry', {
        'seconds': seconds,
      });
    } catch (_) {
      return false;
    }
  }

  Future<bool?> consumeExpiryTestStop() async {
    try {
      return await _expiryChannel.invokeMethod<bool>('consumeExpiryTestStop');
    } catch (_) {
      return false;
    }
  }

  Future<List<String>> getLocalIpAddresses() async => const [];

  Future<List<String>> getLocalGateways() async => const [];

  Future<String?> getCurrentDns() async => await service?.getCurrentDns();

  Future<bool> hasPhysicalNetwork() async => true;

  Future<bool?> quickResponse() async => false;

  Future<bool> isSmartStopped() async => await service?.isSmartStopped() ?? false;

  Future<bool> isSmartStopOverride() async => false;

  Future<bool?> clearSmartStopOverride() async => false;

  Future<bool?> smartStop() async => null;

  Future<bool?> smartResume(AndroidVpnOptions options) async =>
      service?.startVpn();

  Future<bool> getStatus() async => await service?.getStatus() ?? false;

  Future<void> updateNotificationSpeed(
    String profileName,
    String speedInfo,
  ) async {
    await service?.updateNotificationSpeed(profileName, speedInfo);
  }

  void addListener(VpnListener listener) => _listeners.add(listener);

  void removeListener(VpnListener listener) => _listeners.remove(listener);
}

Vpn? get vpn => system.isAndroid ? Vpn() : null;
