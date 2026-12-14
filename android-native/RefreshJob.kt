package dk.livetvplayer.live_tv_player

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Refreshes the channel list and TV guide while the app is closed, about
 *  every 6 hours while the device is idle: runs the app's Dart backgroundMain() in a
 *  headless Flutter engine, which skips the work if the app is open. */
class RefreshJob : JobService() {
    private var engine: FlutterEngine? = null

    override fun onStartJob(params: JobParameters): Boolean {
        Handler(Looper.getMainLooper()).post {
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
                val e = FlutterEngine(applicationContext)
                engine = e
                MethodChannel(e.dartExecutor.binaryMessenger, "livetv/background")
                    .setMethodCallHandler { call, result ->
                        if (call.method == "done") {
                            result.success(null)
                            finish(params, e)
                        } else result.notImplemented()
                    }
                e.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "backgroundMain")
                )
                // Safety net: ends this run (and only this run) after 9 minutes.
                Handler(Looper.getMainLooper()).postDelayed({ finish(params, e) }, 9 * 60 * 1000L)
            } catch (e: Exception) {
                jobFinished(params, false)
            }
        }
        return true
    }

    private fun finish(params: JobParameters, run: FlutterEngine) {
        val e = engine ?: return
        if (e !== run) return // an older run's timer: not this one
        engine = null
        try {
            e.destroy()
        } catch (_: Exception) {
        }
        jobFinished(params, false)
    }

    override fun onStopJob(params: JobParameters): Boolean {
        engine?.destroy()
        engine = null
        return true
    }

    companion object {
        private const val JOB_ID = 4720
        private const val INTERVAL = 6 * 60 * 60 * 1000L

        /** Called on every app start; keeps one periodic job. */
        fun ensureScheduled(context: Context) {
            val js = context.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
            val existing = js.allPendingJobs.firstOrNull { it.id == JOB_ID }
            if (existing != null && existing.intervalMillis == INTERVAL && existing.isRequireDeviceIdle) return
            // Every 6 hours, and only while the device is idle (TV in standby),
            // so it never competes with whatever is playing in another app.
            val job = JobInfo.Builder(JOB_ID, ComponentName(context, RefreshJob::class.java))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setRequiresDeviceIdle(true)
                .setPeriodic(INTERVAL)
                .setPersisted(true) // survives reboots (RECEIVE_BOOT_COMPLETED)
                .build()
            try {
                js.schedule(job)
            } catch (_: Exception) {
            }
        }
    }
}
