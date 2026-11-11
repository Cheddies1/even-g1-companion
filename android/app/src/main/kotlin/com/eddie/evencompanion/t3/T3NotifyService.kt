package com.eddie.evencompanion.t3

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.eddie.evencompanion.MainActivity
import com.eddie.evencompanion.R

/**
 * T3 Code thread notifications (docs/plans/t3-notifications.md).
 *
 * Its own `specialUse` foreground service, separate from
 * [com.eddie.evencompanion.service.CompanionForegroundService]: that one
 * follows the Flutter engine and stops when the app is swiped away, while
 * this one must keep listening with or without the app, the engine or the
 * glasses. Its ongoing notification sits on a minimum-importance channel.
 *
 * Each thread that needs Eddie gets one notification (tag = thread id),
 * updated in place and cancelled when the relay clears it. Glance relays
 * them to the glasses and Galaxy Wearable mirrors them to the watch.
 */
class T3NotifyService : Service(), T3RelayClient.Listener {

    private var client: T3RelayClient? = null
    private lateinit var book: AttentionBook
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var connected = false
    @Volatile private var detail = "starting"

    override fun onCreate() {
        super.onCreate()
        ensureChannels(this)
        book = AttentionBook.fromJson(prefs(this).getString(KEY_BOOK, null))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isEnabled(this)) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            ServiceCompat.startForeground(
                this, SERVICE_NOTIFICATION_ID, serviceNotification(),
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0,
            )
        } catch (e: Exception) {
            Log.w(TAG, "foreground start refused; T3 notifications stay off until the app is opened", e)
            stopSelf()
            return START_NOT_STICKY
        }
        if (client == null) {
            client = T3RelayClient({ baseUrl(this) }, prefs(this).getString(KEY_CURSOR, null), this).also { it.start() }
            watchNetwork()
            Log.i(TAG, "started against ${baseUrl(this)}, ${book.size} item(s) restored")
        }
        when (intent?.action) {
            ACTION_RESET -> {
                synchronized(this) {
                    perform(book.clear())
                    persist(null)
                }
                client?.resetCursor()
            }
            ACTION_STATUS -> logStatus()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        client?.stop()
        client = null
        networkCallback?.let {
            runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it) }
        }
        networkCallback = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // --- relay listener (client thread) ---

    override fun onSnapshot(snapshot: AttentionSnapshot) {
        synchronized(this) {
            perform(book.applySnapshot(snapshot.items))
            persist(snapshot.cursor)
        }
        refreshServiceNotification()
    }

    override fun onEvent(event: RelayEvent, cursor: String?) {
        val actions = synchronized(this) {
            book.apply(event).also {
                perform(it)
                persist(cursor)
            }
        }
        if (actions.isNotEmpty()) refreshServiceNotification()
        Log.i(TAG, "event $event -> ${actions.size} action(s)")
    }

    override fun onConnection(connected: Boolean, detail: String) {
        if (this.connected == connected && this.detail == detail) return
        this.connected = connected
        this.detail = detail
        Log.i(TAG, "connection: ${if (connected) "up" else "down"} ($detail)")
        refreshServiceNotification()
    }

    // --- notifications ---

    private fun perform(actions: List<AttentionBook.Action>) {
        val nm = NotificationManagerCompat.from(this)
        for (a in actions) when (a) {
            is AttentionBook.Action.Cancel -> nm.cancel(a.threadId, THREAD_NOTIFICATION_ID)
            is AttentionBook.Action.Post -> {
                if (!canPost()) {
                    Log.w(TAG, "notifications not permitted; dropped ${a.item.threadId}")
                    continue
                }
                nm.notify(a.item.threadId, THREAD_NOTIFICATION_ID, threadNotification(a.item, a.alert))
            }
        }
    }

    private fun threadNotification(item: AttentionItem, alert: Boolean): Notification {
        // Glance shows "<title>: <text>" on the glasses, so the summary goes in the
        // content text, not only in the expanded style.
        val head = if (item.project.isNotEmpty()) "${item.stateLabel} (${item.project})" else item.stateLabel
        val text = if (item.summary.isNotEmpty()) "$head: ${item.summary}" else head
        return NotificationCompat.Builder(this, if (item.isUrgent) CHANNEL_WAITING else CHANNEL_THREADS)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(item.title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setSubText("T3")
            .setCategory(if (item.isUrgent) Notification.CATEGORY_REMINDER else Notification.CATEGORY_STATUS)
            .setPriority(if (item.isUrgent) NotificationCompat.PRIORITY_HIGH else NotificationCompat.PRIORITY_DEFAULT)
            .setContentIntent(openT3Intent())
            .setAutoCancel(true)
            .setOnlyAlertOnce(!alert)
            .setSilent(!alert)
            .build()
    }

    private fun serviceNotification(): Notification {
        val waiting = book.all().count { it.isUrgent }
        val text = when {
            !connected -> "Reconnecting to T3 ($detail)"
            book.size == 0 -> "Connected. Nothing needs you."
            waiting > 0 -> "Connected. ${book.size} thread(s) need you, $waiting waiting for input."
            else -> "Connected. ${book.size} thread(s) need you."
        }
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_SERVICE)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("T3 alerts")
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setContentIntent(open)
            .build()
    }

    private fun refreshServiceNotification() {
        if (!canPost()) return
        NotificationManagerCompat.from(this).notify(SERVICE_NOTIFICATION_ID, serviceNotification())
    }

    /** The T3 app if installed (no per-thread deep link is known), else the companion. */
    private fun openT3Intent(): PendingIntent {
        val launch = packageManager.getLaunchIntentForPackage(T3_PACKAGE)
            ?: Intent(this, MainActivity::class.java)
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return PendingIntent.getActivity(
            this, 1, launch, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun canPost() = Build.VERSION.SDK_INT < 33 ||
        ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) ==
        PackageManager.PERMISSION_GRANTED

    private fun persist(cursor: String?) {
        prefs(this).edit().putString(KEY_BOOK, book.toJson()).putString(KEY_CURSOR, cursor).apply()
    }

    private fun watchNetwork() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                Log.i(TAG, "network available; reconnecting")
                client?.reconnectNow()
            }
        }
        runCatching { cm.registerDefaultNetworkCallback(cb) }
            .onSuccess { networkCallback = cb }
            .onFailure { Log.w(TAG, "network callback unavailable", it) }
    }

    private fun logStatus() {
        Log.i(TAG, "status: enabled=${isEnabled(this)} url=${baseUrl(this)} connected=$connected ($detail) " +
            "cursor=${prefs(this).getString(KEY_CURSOR, null)} items=${book.all().map { "${it.threadId}:${it.state}" }}")
    }

    companion object {
        private const val TAG = "G1T3"
        const val DEFAULT_BASE_URL = "https://deepthought.tail082c0b.ts.net:9447"
        private const val T3_PACKAGE = "com.t3tools.t3code"

        private const val CHANNEL_WAITING = "t3_waiting"
        private const val CHANNEL_THREADS = "t3_threads"
        private const val CHANNEL_SERVICE = "t3_service"
        // Distinct from 4102 (companion) and 4103 (phone capture).
        private const val SERVICE_NOTIFICATION_ID = 4104
        private const val THREAD_NOTIFICATION_ID = 4105

        private const val PREFS = "t3_notify"
        private const val KEY_ENABLED = "enabled"
        private const val KEY_URL = "base_url"
        private const val KEY_BOOK = "book"
        private const val KEY_CURSOR = "cursor"

        private const val ACTION_RESET = "com.eddie.evencompanion.t3.RESET"
        private const val ACTION_STATUS = "com.eddie.evencompanion.t3.STATUS"
        private const val ACTION_DEBUG = "com.eddie.evencompanion.T3_NOTIFY"
        private var debugRegistered = false

        private fun prefs(c: Context) = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        fun isEnabled(c: Context) = prefs(c).getBoolean(KEY_ENABLED, false)

        fun baseUrl(c: Context): String =
            prefs(c).getString(KEY_URL, null)?.takeIf { it.isNotBlank() } ?: DEFAULT_BASE_URL

        fun setEnabled(c: Context, enabled: Boolean) {
            prefs(c).edit().putBoolean(KEY_ENABLED, enabled).apply()
            if (enabled) start(c) else stop(c)
        }

        /** Starts if enabled; a no-op otherwise. Safe to call repeatedly. */
        fun start(c: Context, action: String? = null) {
            if (!isEnabled(c)) return
            runCatching {
                ContextCompat.startForegroundService(c, Intent(c, T3NotifyService::class.java).setAction(action))
            }.onFailure { Log.w(TAG, "could not start T3 notifications", it) }
        }

        fun stop(c: Context) {
            c.stopService(Intent(c, T3NotifyService::class.java))
            NotificationManagerCompat.from(c).cancel(SERVICE_NOTIFICATION_ID)
        }

        /** The shade was emptied (reboot, update): forget what was shown so the next snapshot posts it again. */
        fun forgetShown(c: Context) {
            prefs(c).edit().remove(KEY_BOOK).remove(KEY_CURSOR).apply()
        }

        fun statusForDart(c: Context): Map<String, Any?> =
            mapOf("enabled" to isEnabled(c), "baseUrl" to baseUrl(c))

        private fun ensureChannels(c: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = c.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_WAITING, "T3: needs input", NotificationManager.IMPORTANCE_HIGH)
                    .apply { description = "A T3 Code thread is blocked on an approval, question or secret" },
            )
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_THREADS, "T3: your turn and failures", NotificationManager.IMPORTANCE_DEFAULT)
                    .apply { description = "A T3 Code thread finished its run, failed or was interrupted" },
            )
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_SERVICE, "T3: connection", NotificationManager.IMPORTANCE_MIN)
                    .apply { description = "Ongoing status of the T3 relay connection" },
            )
        }

        /**
         * Debuggable builds only:
         *   adb shell am broadcast -p com.eddie.evencompanion -a com.eddie.evencompanion.T3_NOTIFY \
         *     --es cmd on|off|status|reset [--es url <base url>]
         * `url` overrides the relay base URL (an empty value restores the default).
         */
        fun registerDebugReceiver(activity: Activity) {
            val debuggable = (activity.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
            if (!debuggable || debugRegistered) return
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    intent.getStringExtra("url")?.let { url ->
                        prefs(context).edit().putString(KEY_URL, url).remove(KEY_CURSOR).apply()
                        stop(context)
                    }
                    when (intent.getStringExtra("cmd")) {
                        "on" -> setEnabled(context, true)
                        "off" -> setEnabled(context, false)
                        "reset" -> start(context, ACTION_RESET)
                        else -> {
                            start(context, ACTION_STATUS)
                            if (!isEnabled(context)) Log.i(TAG, "status: disabled, url=${baseUrl(context)}")
                        }
                    }
                }
            }
            val ctx = activity.applicationContext
            val filter = IntentFilter(ACTION_DEBUG)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                ctx.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
            } else {
                ctx.registerReceiver(receiver, filter)
            }
            debugRegistered = true
            Log.i(TAG, "T3_NOTIFY debug receiver registered")
        }
    }
}

/** Restarts the listener after a reboot or an app update, if it was enabled. */
class T3BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            // Both empty the app's notifications from the shade (an update too:
            // verified on the S24 Ultra 2026-11-11), so post everything again.
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
                T3NotifyService.forgetShown(context)
                T3NotifyService.start(context)
            }
        }
    }
}
