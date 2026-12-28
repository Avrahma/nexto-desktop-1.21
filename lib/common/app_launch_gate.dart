import 'package:flutter/foundation.dart';

import 'app_subscription_importer.dart';

/// 登录后的下发闸门。
///
/// 目标：登录成功后不要立刻跳到首页，而是在登录页把「获取订阅 → 下载配置 →
/// 启用线路」跑完，成功后才放行进入主界面；失败则停在登录页显示失败原因，
/// 只提供「重试」。
///
/// 该闸门只控制「是否允许显示首页」，不参与任何下发逻辑：
/// 真正的下发仍由 AppGate 原有的同步流程执行。
class AppLaunchGate {
  AppLaunchGate._();

  /// 是否允许进入首页。登录成功时为 false，同步成功后才置 true。
  ///
  /// 冷启动（已登录直接进入）会在启动时直接置 true，保持原有体验。
  static final ValueNotifier<bool> homeReady = ValueNotifier<bool>(false);

  /// 下发失败原因，仅在下发未完成时展示。
  static final ValueNotifier<String?> error = ValueNotifier<String?>(null);

  /// 失败发生在哪一步（如「正在下载配置 1/2」），便于定位问题。
  static final ValueNotifier<String> failedStage = ValueNotifier<String>('');

  /// 失败后由登录页触发的重试动作，由 AppGate 注册。
  static Future<void> Function()? retry;

  /// 新登录开始：回到「未就绪」，清空上一次的失败原因。
  static void begin() {
    homeReady.value = false;
    error.value = null;
    failedStage.value = '';
  }

  /// 下发完成（或无需下发）：放行进入首页。
  static void markReady() {
    error.value = null;
    failedStage.value = '';
    homeReady.value = true;
  }

  /// 下发失败：只在尚未放行时记录原因，避免影响已在首页的使用。
  static void markFailed(String? message) {
    if (homeReady.value) {
      return;
    }
    final text = (message ?? '').trim();
    final stage = AppSubscriptionImporter.stage.value.trim();
    failedStage.value = stage;
    error.value = text.isEmpty ? '下发失败（未知原因）' : text;
  }

  /// 退出登录 / 冷启动复位。
  static void reset() {
    homeReady.value = false;
    error.value = null;
    failedStage.value = '';
  }
}
