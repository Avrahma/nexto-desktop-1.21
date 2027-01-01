package com.appshub.bettbox

import android.app.Application
import android.content.Context

import io.flutter.FlutterInjector

class BettboxApplication : Application() {
    companion object {
        private lateinit var instance: BettboxApplication
        fun getAppContext(): Context = instance.applicationContext
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        // 崩溃记录最先安装，确保后续任何初始化异常都能落盘。
        installCrashHandler()
        // 原生崩溃（SIGSEGV/SIGABRT）不会走 Java 未捕获异常处理器，
        // 这里从系统退出原因里取回 tombstone，供下次启动展示。
        recordLastExitReason()
        GlobalState.updateIsStopping(false)
        FlutterInjector.instance().flutterLoader().startInitialization(this)
        runCatching {
            com.appshub.bettbox.expiry.SubscriptionExpiryGuard.reschedule(this)
        }
    }

    /** 未捕获异常写文件，便于用户无电脑时反馈崩溃原因。 */
    private fun installCrashHandler() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching {
                val file = java.io.File(cacheDir, "nexto_native_crash.txt")
                file.writeText(
                    buildString {
                        append(java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", java.util.Locale.US).format(java.util.Date()))
                        append("\nthread=").append(thread.name)
                        append("\n").append(android.util.Log.getStackTraceString(throwable))
                    }
                )
            }
            previous?.uncaughtException(thread, throwable)
        }
    }

    /**
     * 读取系统记录的上次进程退出原因（Android 11+）。
     * 原生崩溃不会触发 Java 未捕获异常处理器，只能从这里拿到 tombstone。
     * 仅在本次启动时还没有崩溃记录文件的情况下写入，避免覆盖本次真实崩溃。
     */
    private fun recordLastExitReason() {
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.R) {
            return
        }
        runCatching {
            val crashFile = java.io.File(cacheDir, "nexto_native_crash.txt")
            if (crashFile.exists()) {
                return
            }
            val am = getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager
            val reasons = am.getHistoricalProcessExitReasons(packageName, 0, 5)
            val sb = StringBuilder()
            for (info in reasons) {
                val reason = info.reason
                if (reason != android.app.ApplicationExitInfo.REASON_CRASH_NATIVE &&
                    reason != android.app.ApplicationExitInfo.REASON_CRASH &&
                    reason != android.app.ApplicationExitInfo.REASON_ANR
                ) {
                    continue
                }
                sb.append("time=")
                    .append(
                        java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", java.util.Locale.US)
                            .format(java.util.Date(info.timestamp))
                    )
                    .append("\nreason=").append(reason)
                    .append(" status=").append(info.status)
                    .append(" importance=").append(info.importance)
                    .append("\ndesc=").append(info.description ?: "")
                    .append("\n")
                runCatching {
                    info.traceInputStream?.use { input ->
                        sb.append(input.readBytes().toString(Charsets.UTF_8).take(12000))
                    }
                }
                sb.append("\n=====\n")
            }
            if (sb.isNotEmpty()) {
                crashFile.writeText(sb.toString())
            }
        }
    }
}