package dev.cricket.cricket

import android.annotation.SuppressLint
import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.ServiceInfo
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import org.json.JSONObject

/**
 * The watch: listens for the user's own beacons while the app is closed and
 * raises a notification when one of them is in trouble (docs/app.md, D-51).
 *
 * A foreground service, because Android gives a closed app no scan results
 * otherwise; its types are connectedDevice (Bluetooth) and location (scan
 * results count as location: the app does not declare neverForLocation, which
 * would filter beacon advertising out). It must be started while the app is on
 * screen. The Flutter side may be gone, so everything here is native: the list
 * of own beacons and what was heard are kept in this service's preferences.
 */
@SuppressLint("MissingPermission") // checked by CricketBle before the service is started
class WatchService : Service() {
    companion object {
        private const val TAG = "CricketWatch"
        private const val PREFS = "cricket_watch"
        private const val KEY_ON = "on"
        private const val KEY_MINE = "mine" // JSON: beacon id (decimal) -> label
        private const val KEY_SEEN = "seen" // JSON: beacon id -> last packet
        private const val CH_WATCH = "watch"
        private const val CH_ALARM = "alarm"
        private const val NOTE_WATCH = 1
        private const val NOTE_STOPPED = 2
        private const val ACTION_STOP = "dev.cricket.cricket.WATCH_STOP"
        private const val ACTION_TEST = "dev.cricket.cricket.WATCH_TEST"

        /** Under the 5 min after which Android downgrades a filtered scan (CricketBle). */
        private const val SCAN_REFRESH_MS = 270_000L
        /** A beacon silent this long and heard again in the same trouble is news again. */
        private const val RENOTIFY_SILENCE_MS = 10 * 60_000L
        private const val SAVE_EVERY_MS = 10_000L
        /** An armed drone must be heard this long before it counts as flying without its RC link. */
        private const val FLYAWAY_AFTER_MS = 5_000L
        private const val STATUS_LEN = 23

        @Volatile var running = false
            private set

        /** Called on the main thread when the service starts or stops (set by CricketBle). */
        @Volatile var onChange: (() -> Unit)? = null

        private fun prefs(ctx: Context) = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

        /** Whether the user wants the watch on (it may have been stopped by the system). */
        fun wanted(ctx: Context) = prefs(ctx).getBoolean(KEY_ON, false)

        fun start(ctx: Context, mine: Map<String, String>) {
            prefs(ctx).edit().putBoolean(KEY_ON, true).putString(KEY_MINE, JSONObject(mine).toString()).apply()
            ctx.startForegroundService(Intent(ctx, WatchService::class.java))
        }

        fun stop(ctx: Context) {
            prefs(ctx).edit().putBoolean(KEY_ON, false).apply()
            ctx.stopService(Intent(ctx, WatchService::class.java))
        }

        /** Beacons heard by the service, for the app to take over: id -> {st, addr, t, rssi, lat, lon, acc}. */
        fun seen(ctx: Context): String = prefs(ctx).getString(KEY_SEEN, "{}") ?: "{}"
    }

    /** What is wrong with a beacon, as far as a notification goes. */
    private enum class Trouble { NONE, ALARM, FLYAWAY, LOW_BATTERY }

    private class Heard(var trouble: Trouble = Trouble.NONE, var mode: Int = -1, var lastMs: Long = 0, var savedMs: Long = 0,
                        var armedHeardMs: Long = 0)

    private val main = Handler(Looper.getMainLooper())
    private var mine: Map<Long, String> = emptyMap()
    private val heard = HashMap<Long, Heard>()
    private var seen = JSONObject()
    private var scanning = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            prefs(this).edit().putBoolean(KEY_ON, false).apply()
            stopSelf()
            return START_NOT_STICKY
        }
        createChannels()
        loadMine()
        try {
            seen = JSONObject(seen(this))
        } catch (_: Exception) {
            seen = JSONObject()
        }
        // nothing is kept about a beacon that is no longer the user's own
        seen.keys().asSequence().toList().filter { it.toLongOrNull() !in mine }.forEach { seen.remove(it) }
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTE_WATCH, watchNotification(),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
            } else {
                startForeground(NOTE_WATCH, watchNotification())
            }
        } catch (e: Exception) {
            // Android restarts a killed service in the background, where a
            // location-type service may not start: the user has to open the app.
            Log.w(TAG, "cannot run in the foreground: $e")
            notifyStopped()
            stopSelf()
            return START_NOT_STICKY
        }
        notifications().cancel(NOTE_STOPPED)
        running = true
        onChange?.invoke()
        startScan()
        listenForTestPackets()
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        onChange?.invoke()
        stopScan()
        testReceiver?.let { try { unregisterReceiver(it) } catch (_: Exception) {} }
        testReceiver = null
        saveSeen()
        super.onDestroy()
    }

    private fun loadMine() {
        val m = HashMap<Long, String>()
        try {
            val j = JSONObject(prefs(this).getString(KEY_MINE, "{}") ?: "{}")
            for (k in j.keys()) m[k.toLong()] = j.getString(k)
        } catch (e: Exception) {
            Log.w(TAG, "own beacon list is damaged: $e")
        }
        mine = m
    }

    // ---------------------------------------------------------------- scan

    private val scanCb = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, r: ScanResult) = onPacket(r)
        override fun onBatchScanResults(results: MutableList<ScanResult>) = results.forEach(::onPacket)
        override fun onScanFailed(errorCode: Int) {
            Log.w(TAG, "scan failed, code $errorCode")
            scanning = false
            cancelRefresh()
            main.postDelayed(scanRefresh, 30_000)
        }
    }

    private val scanRefresh = Runnable { startScan() }

    /**
     * The regular restart runs on an alarm, not on the handler: a handler's
     * clock stops while the phone sleeps, the scan would pass Android's 5-min
     * timeout and be downgraded to a twentieth of the time.
     */
    private val refreshAlarm = AlarmManager.OnAlarmListener { startScan() }

    private fun scheduleRefresh() {
        try {
            getSystemService(AlarmManager::class.java)?.setWindow(AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + SCAN_REFRESH_MS, 20_000, "cricket-watch", refreshAlarm, main)
        } catch (e: Exception) {
            Log.w(TAG, "no alarm for the scan refresh: $e")
            main.postDelayed(scanRefresh, SCAN_REFRESH_MS)
        }
    }

    private fun cancelRefresh() {
        main.removeCallbacks(scanRefresh)
        try { getSystemService(AlarmManager::class.java)?.cancel(refreshAlarm) } catch (_: Exception) {}
    }

    /**
     * Debug builds only: a status payload sent from a computer is taken as a
     * received packet, so notifications can be tried without a beacon:
     *   adb shell am broadcast -a dev.cricket.cricket.WATCH_TEST --es st <46 hex digits> --ei rssi -80
     */
    private var testReceiver: BroadcastReceiver? = null

    private fun listenForTestPackets() {
        if (testReceiver != null || applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                val hex = intent?.getStringExtra("st") ?: return
                val d = try {
                    ByteArray(hex.length / 2) { hex.substring(2 * it, 2 * it + 2).toInt(16).toByte() }
                } catch (_: Exception) {
                    return
                }
                onStatus(d, intent.getIntExtra("rssi", -80), "00:00:00:00:00:00")
            }
        }
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(r, IntentFilter(ACTION_TEST), Context.RECEIVER_EXPORTED)
        } else {
            registerReceiver(r, IntentFilter(ACTION_TEST))
        }
        testReceiver = r
    }

    private fun startScan() {
        cancelRefresh()
        scheduleRefresh()
        val scanner = getSystemService(BluetoothManager::class.java)?.adapter?.bluetoothLeScanner
        if (scanner == null) { // Bluetooth is off: look again soon, it may be switched back on
            scanning = false
            cancelRefresh()
            main.postDelayed(scanRefresh, 30_000)
            return
        }
        try {
            if (scanning) scanner.stopScan(scanCb)
            // BALANCED listens a quarter of the time and keeps doing so with the
            // screen off; LOW_POWER drops to a twentieth there, too little for a
            // beacon passed in a car.
            val settings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_BALANCED)
                .setLegacy(false)
                .setPhy(ScanSettings.PHY_LE_ALL_SUPPORTED)
                .setReportDelay(0)
                .build()
            val filter = ScanFilter.Builder()
                .setManufacturerData(CricketBle.COMPANY_ID, byteArrayOf(CricketBle.PROTOCOL_VERSION), byteArrayOf(0xFF.toByte()))
                .build()
            scanner.startScan(listOf(filter), settings, scanCb)
            scanning = true
        } catch (e: Exception) {
            Log.w(TAG, "scan not started: $e")
            scanning = false
        }
    }

    private fun stopScan() {
        cancelRefresh()
        if (!scanning) return
        scanning = false
        try {
            getSystemService(BluetoothManager::class.java)?.adapter?.bluetoothLeScanner?.stopScan(scanCb)
        } catch (_: Exception) {}
    }

    /** Status payload (docs/protocol.md): version, id u32 LE, mode, flags, ..., flags 2 at 22. */
    private fun onPacket(r: ScanResult) {
        val d = r.scanRecord?.getManufacturerSpecificData(CricketBle.COMPANY_ID) ?: return
        onStatus(d, r.rssi, r.device.address)
    }

    private fun onStatus(d: ByteArray, rssi: Int, address: String) {
        if (d.size < STATUS_LEN || d[0] != CricketBle.PROTOCOL_VERSION) return
        val id = (d[1].toLong() and 0xFF) or ((d[2].toLong() and 0xFF) shl 8) or
            ((d[3].toLong() and 0xFF) shl 16) or ((d[4].toLong() and 0xFF) shl 24)
        val label = mine[id] ?: return
        val mode = d[5].toInt() and 0xFF
        val flags2 = d[22].toInt() and 0xFF
        val now = SystemClock.elapsedRealtime()
        val h = heard.getOrPut(id) { Heard() }
        var trouble = troubleOf(mode, flags2)
        // The tag may send one last packet between raising its flying flag and
        // silencing the radio at an ordinary take-off: only packets that keep
        // coming mean the radio was switched back on for a lost RC link.
        if (trouble == Trouble.FLYAWAY) {
            if (h.armedHeardMs == 0L || now - h.lastMs > FLYAWAY_AFTER_MS * 2) h.armedHeardMs = now
            if (now - h.armedHeardMs < FLYAWAY_AFTER_MS) trouble = h.trouble
        } else {
            h.armedHeardMs = 0
        }
        val back = h.lastMs != 0L && now - h.lastMs > RENOTIFY_SILENCE_MS
        val changed = trouble != h.trouble
        if (trouble == Trouble.NONE) {
            if (changed) notifications().cancel(noteId(id)) // found, silenced or flying normally again
        } else if (changed || back) {
            notifyTrouble(id, label, trouble, mode, rssi, back && !changed, quiet = false)
        } else if (mode != h.mode) {
            // the same trouble went on (the quiet alarm became loud): new words, no second sound
            notifyTrouble(id, label, trouble, mode, rssi, false, quiet = true)
        }
        h.trouble = trouble
        h.mode = mode
        h.lastMs = now
        if (changed || now - h.savedMs >= SAVE_EVERY_MS) {
            h.savedMs = now
            remember(id, d.copyOf(STATUS_LEN), rssi, address)
        }
    }

    /**
     * Modes: 0 on the drone, 1 escalate, 2 alarm, 3 beacon, 4 standby, 5 low battery.
     * Flags 2: bit 1 flying, bit 5 the quiet alarm is only for the missing RC link.
     */
    private fun troubleOf(mode: Int, flags2: Int): Trouble = when {
        // The transmitter was switched off before the drone's battery: the beacon
        // chirps for 45 s and the owner is standing next to it. News only if it
        // grows into the alarm.
        mode == 1 && flags2 and 0x20 != 0 -> Trouble.NONE
        mode in 1..3 -> Trouble.ALARM
        // The radio is silent in a normal flight: an armed drone that is heard has lost its RC link.
        mode == 0 && flags2 and 0x02 != 0 -> Trouble.FLYAWAY
        mode == 5 -> Trouble.LOW_BATTERY
        else -> Trouble.NONE
    }

    /** Last packet of an own beacon, kept for the app: it may have its only known position. */
    private fun remember(id: Long, status: ByteArray, rssi: Int, address: String) {
        val j = JSONObject()
            .put("st", Base64.encodeToString(status, Base64.NO_WRAP))
            .put("addr", address)
            .put("t", System.currentTimeMillis())
            .put("rssi", rssi)
        // Whatever fix the phone already has; the watch does not run GPS itself.
        try {
            val loc = getSystemService(LocationManager::class.java)?.getLastKnownLocation(LocationManager.PASSIVE_PROVIDER)
            if (loc != null && loc.hasAccuracy() && loc.accuracy <= 50 &&
                SystemClock.elapsedRealtimeNanos() - loc.elapsedRealtimeNanos < 60_000_000_000L) {
                j.put("lat", loc.latitude).put("lon", loc.longitude).put("acc", loc.accuracy.toDouble())
            }
        } catch (_: Exception) {}
        seen.put(id.toString(), j)
        saveSeen()
    }

    private fun saveSeen() = prefs(this).edit().putString(KEY_SEEN, seen.toString()).apply()

    // ---------------------------------------------------------------- notifications

    private fun notifications() = getSystemService(NotificationManager::class.java)

    private fun noteId(id: Long) = 1000 + (id and 0x3FFFFFFF).toInt()

    private fun createChannels() {
        val nm = notifications()
        nm.createNotificationChannel(NotificationChannel(CH_WATCH, "Сторож работает", NotificationManager.IMPORTANCE_LOW)
            .apply { description = "Постоянное уведомление, пока Cricket слушает эфир в фоне" })
        nm.createNotificationChannel(NotificationChannel(CH_ALARM, "Тревога маячка", NotificationManager.IMPORTANCE_HIGH)
            .apply { description = "Свой маячок в тревоге, в полёте без связи или с севшей батареей" })
    }

    private fun openApp(): PendingIntent = PendingIntent.getActivity(this, 0,
        Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun watchNotification(): Notification {
        val stop = PendingIntent.getService(this, 1,
            Intent(this, WatchService::class.java).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE)
        val names = mine.values.sorted().joinToString(", ")
        return Notification.Builder(this, CH_WATCH)
            .setSmallIcon(R.drawable.ic_stat_cricket)
            .setContentTitle("Cricket сторожит маячки")
            .setContentText(if (names.isEmpty()) "Своих маячков нет" else "Сообщит о тревоге: $names")
            .setContentIntent(openApp())
            .setOngoing(true)
            .addAction(Notification.Action.Builder(null as android.graphics.drawable.Icon?, "Выключить", stop).build())
            .build()
    }

    private fun notifyTrouble(id: Long, label: String, trouble: Trouble, mode: Int, rssi: Int, heardAgain: Boolean, quiet: Boolean) {
        val what = when (trouble) {
            Trouble.ALARM -> when (mode) {
                1 -> "тревога начинается"
                3 -> "потерян, работает маяком"
                else -> "тревога, маячок пищит"
            }
            Trouble.FLYAWAY -> "в полёте без связи с пультом"
            Trouble.LOW_BATTERY -> "батарея маячка садится"
            Trouble.NONE -> return
        }
        val n = Notification.Builder(this, CH_ALARM)
            .setSmallIcon(R.drawable.ic_stat_cricket)
            .setContentTitle("$label: $what")
            .setContentText((if (heardAgain) "Снова слышен. " else "") + "Сигнал $rssi дБм. Нажмите, чтобы искать")
            .setContentIntent(openApp())
            .setAutoCancel(true)
            .setCategory(Notification.CATEGORY_ALARM)
            .setOnlyAlertOnce(quiet)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .build()
        notifications().notify(noteId(id), n)
        Log.i(TAG, "$label: $what" + if (quiet) " (text only)" else "")
    }

    private fun notifyStopped() {
        createChannels()
        val n = Notification.Builder(this, CH_ALARM)
            .setSmallIcon(R.drawable.ic_stat_cricket)
            .setContentTitle("Сторож Cricket остановлен системой")
            .setContentText("Откройте приложение — он включится снова")
            .setContentIntent(openApp())
            .setAutoCancel(true)
            .build()
        notifications().notify(NOTE_STOPPED, n)
    }
}
