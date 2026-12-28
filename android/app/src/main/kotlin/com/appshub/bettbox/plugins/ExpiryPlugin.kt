package com.appshub.bettbox.plugins

import com.appshub.bettbox.BettboxApplication
import com.appshub.bettbox.expiry.SubscriptionExpiryGuard
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 套餐到期原生守卫的 MethodChannel 入口。
 *
 * 独立于新版 ServicePlugin/VpnPlugin，仅暴露到期相关方法，
 * Dart 侧通过 appshub/expiry 通道调用。
 */
class ExpiryPlugin(private val messenger: BinaryMessenger) {

    companion object {
        const val CHANNEL = "appshub/expiry"
    }

    fun register() {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            val ctx = BettboxApplication.getAppContext()
            when (call.method) {
                "setExpiryDeadline" -> {
                    val expiresAt = (call.argument<Number>("expiresAt") ?: 0).toLong()
                    val expired = call.argument<Boolean>("expired") ?: false
                    runCatching { SubscriptionExpiryGuard.setDeadline(ctx, expiresAt, expired) }
                    result.success(true)
                }
                "consumeExpiryAutoStop" -> {
                    result.success(
                        runCatching { SubscriptionExpiryGuard.consumeAutoStopped(ctx) }
                            .getOrDefault(false)
                    )
                }
                "expiryStatus" -> {
                    result.success(
                        runCatching { SubscriptionExpiryGuard.statusSnapshot(ctx) }
                            .getOrElse { "读取失败：${it.message}" }
                    )
                }
                "simulateExpiry" -> {
                    val seconds = (call.argument<Number>("seconds") ?: 60).toLong()
                    runCatching { SubscriptionExpiryGuard.startSimulatedExpiry(ctx, seconds) }
                    result.success(true)
                }
                "consumeExpiryTestStop" -> {
                    result.success(
                        runCatching { SubscriptionExpiryGuard.consumeTestStop(ctx) }
                            .getOrDefault(false)
                    )
                }
                else -> result.notImplemented()
            }
        }
    }
}
