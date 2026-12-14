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
 *  every 6 hours while the device is idle: runs the app's Dart backgroundMain()
 *  in a headless Flutter engine, which skips the work if nothing is due.
 *
 *  If the app's own engine still lives in this process (the app was only
 *  sent to the background), no second engine is started: the running app is
 *  asked to refresh instead, so only one engine ever writes the app's files. */
class RefreshJob : JobService() {
    private val handler = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var params: JobParameters? = null
    private var timeout: Runnable? = null

    override fun onStartJob(params: JobParameters): Boolean {
        handler.post { start(params) }
        return true
    }

    private fun start(params: JobParameters) {
        endRun(reportTo = null) // leftovers of an earlier run, if any
        this.params = params
        running = this
        // Safety net: ends this run (and only this run) after 9 minutes.
        val t = Runnable { if (this.params === params) endRun(reportTo = params) }
        timeout = t
        handler.postDelayed(t, 9 * 60 * 1000L)

        val app = MainActivity.bootChannel
        if (MainActivity.engineAlive && app != null) {
            try {
                app.invokeMethod("backgroundRefresh", null, object : MethodChannel.Result {
                    override fun success(result: Any?) = done(params)
                    override fun error(code: String, msg: String?, details: Any?) = done(params)
                    override fun notImplemented() = done(params)
                })
            } catch (_: Exception) {
                done(params)
            }
            return
        }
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
                        done(params)
                    } else result.notImplemented()
                }
            e.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "backgroundMain")
            )
        } catch (e: Exception) {
            endRun(reportTo = params)
        }
    }

    /** The run for [p] has finished (an older run's answer is ignored). */
    private fun done(p: JobParameters) {
        handler.post { if (params === p) endRun(reportTo = p) }
    }

    /** Ends the current run: timer, headless engine, and (if [reportTo]) tells
     *  the job scheduler it is finished. */
    private fun endRun(reportTo: JobParameters?) {
        timeout?.let { handler.removeCallbacks(it) }
        timeout = null
        val e = engine
        engine = null
        try {
            e?.destroy()
        } catch (_: Exception) {
        }
        params = null
        if (running === this) running = null
        if (reportTo != null) {
            try {
                jobFinished(reportTo, false)
            } catch (_: Exception) {
            }
        }
    }

    override fun onStopJob(params: JobParameters): Boolean {
        handler.post { if (this.params === params) endRun(reportTo = null) }
        return true // try again later
    }

    companion object {
        private const val JOB_ID = 4720
        private const val INTERVAL = 6 * 60 * 60 * 1000L

        @Volatile
        private var running: RefreshJob? = null

        /** The app was opened while a headless refresh runs: stop it (the app
         *  refreshes by itself when something is due). Main thread only. */
        fun stopRunning() {
            val r = running ?: return
            val p = r.params
            r.endRun(reportTo = p)
        }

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
