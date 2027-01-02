package com.appshub.bettbox

import android.app.Application
import android.content.Context
import android.os.Build

import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngineGroup

class BettboxApplication : Application() {
    companion object {
        private lateinit var instance: BettboxApplication
        fun getAppContext(): Context = instance.applicationContext

        /** 外部可见目录：Android/data/<pkg>/files，用户用文件管理器可直接打开。 */
        fun externalLogDir(ctx: Context): java.io.File? =
            runCatching { ctx.getExternalFilesDir(null) }.getOrNull()

        fun bootLog(ctx: Context, msg: String) {
            runCatching {
                val dir = externalLogDir(ctx) ?: return
                val f = java.io.File(dir, "nexto_boot.log")
                val ts = java.text.SimpleDateFormat("MM-dd HH:mm:ss.SSS", java.util.Locale.US)
                    .format(java.util.Date())
                f.appendText("$ts  $msg\n")
            }
        }
    }

    lateinit var engineGroup: FlutterEngineGroup

    override fun onCreate() {
        super.onCreate()
        instance = this
        bootLog(this, "onCreate start sdk=${Build.VERSION.SDK_INT} pkg=$packageName")
        GlobalState.updateIsStopping(false)
        bootLog(this, "GlobalState ok")
        FlutterInjector.instance().flutterLoader().startInitialization(this)
        bootLog(this, "flutterLoader.startInitialization ok")
        engineGroup = FlutterEngineGroup(this)
        bootLog(this, "FlutterEngineGroup ok")
        installCrashHandler()
        bootLog(this, "crashHandler installed")
        runCatching {
            com.appshub.bettbox.expiry.SubscriptionExpiryGuard.reschedule(this)
        }
        bootLog(this, "onCreate end")
    }

    /** 未捕获异常写文件，便于用户无电脑时反馈崩溃原因。 */
    private fun installCrashHandler() {
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching {
                val body = buildString {
                    append(java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", java.util.Locale.US).format(java.util.Date()))
                    append("\nthread=").append(thread.name)
                    append("\n").append(android.util.Log.getStackTraceString(throwable))
                }
                runCatching { java.io.File(cacheDir, "nexto_native_crash.txt").writeText(body) }
                runCatching {
                    externalLogDir(this)?.let { java.io.File(it, "nexto_crash.txt").writeText(body) }
                }
                bootLog(this, "UNCAUGHT on ${thread.name}: ${throwable.javaClass.name}")
            }
            previous?.uncaughtException(thread, throwable)
        }
    }
}
