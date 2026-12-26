package org.hujk.indium

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.PowerManager
import androidx.annotation.RequiresApi
import org.json.JSONObject

/**
 * Keeps the app running while something downloads, with a notification that shows it. From Android 14 on this is a data transfer
 * the user began (it has no time limit); before, a foreground service.
 */
object Background {
    private const val CHANNEL = "downloads"
    const val ID = 1
    private val app get() = AndroidSystem.app
    private val manager by lazy {
        app.getSystemService(NotificationManager::class.java).apply {
            createNotificationChannel(NotificationChannel(CHANNEL, t("Downloads"), NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
        }
    }
    lateinit var notification: Notification
        private set
    /** Asked for; and what runs, once it does. */
    private var isWanted = false
    private var stop: (() -> Unit)? = null
    /** The user is asked for notifications when the first one comes. */
    var asksPermission: (() -> Unit)? = null

    /** Every second while something downloads; without a title: it is over. */
    fun show(values: JSONObject) {
        if (values.isNull("title")) {
            isWanted = false
            stop?.invoke()
            stop = null
            manager.cancel(ID)
            return
        }
        val open = PendingIntent.getActivity(app, 0, Intent(app, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val progress = values.optDouble("progress")
        notification = Notification.Builder(app, CHANNEL).setSmallIcon(R.drawable.notification).setContentTitle(values.getString("title"))
            .setContentText(values.getString("text")).setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_PROGRESS).setProgress(1000, if (progress.isNaN()) 0 else (progress * 1000).toInt(), progress.isNaN()).build()
        val manager = manager
        if (stop != null) return manager.notify(ID, notification)
        if (isWanted) return
        isWanted = true
        asksPermission?.invoke()
        if (Build.VERSION.SDK_INT >= 34) schedule() else app.startForegroundService(Intent(app, DownloadService::class.java))
    }

    /** A task of a plug-in waits for the user, who does not see the app; without a title: not any more. */
    fun remind(values: JSONObject) {
        val task = values.getString("task")
        if (values.isNull("title")) return manager.cancel(task, 0)
        val open = PendingIntent.getActivity(app, task.hashCode(), Intent(app, MainActivity::class.java).putExtra("remind", task), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        manager.notify(task, 0, Notification.Builder(app, CHANNEL).setSmallIcon(R.drawable.notification).setContentTitle(values.getString("title")).setContentText(values.getString("text"))
            .setStyle(Notification.BigTextStyle().bigText(values.getString("text"))).setContentIntent(open).setAutoCancel(true).build())
    }

    @RequiresApi(34)
    private fun schedule() {
        val network = NetworkRequest.Builder().addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET).build()
        val job = JobInfo.Builder(ID, ComponentName(app, DownloadJob::class.java)).setUserInitiated(true).setRequiredNetwork(network).build()
        if (app.getSystemService(JobScheduler::class.java).schedule(job) != JobScheduler.RESULT_SUCCESS) isWanted = false
    }

    /** False: nothing downloads any more. */
    fun began(stop: () -> Unit): Boolean {
        if (!isWanted) return false
        this.stop = stop
        Core.send("background", "state" to "began")
        return true
    }

    /** The system, or the user, ended it. */
    fun taken() {
        if (stop == null) return
        stop = null
        isWanted = false
        Core.send("background", "state" to "ended")
    }
}

@RequiresApi(34)
class DownloadJob : JobService() {
    override fun onStartJob(job: JobParameters): Boolean {
        if (!Background.began { jobFinished(job, false) }) return false
        setNotification(job, Background.ID, Background.notification, JOB_END_NOTIFICATION_POLICY_REMOVE)
        return true
    }

    override fun onStopJob(job: JobParameters): Boolean {
        Background.taken()
        return false
    }
}

class DownloadService : Service() {
    private val awake by lazy { getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Indium:downloads") }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(Background.ID, Background.notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        awake.acquire()
        if (!Background.began { stopSelf() }) stopSelf()
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        if (awake.isHeld) awake.release()
        Background.taken()
    }

    override fun onBind(intent: Intent?) = null
}
