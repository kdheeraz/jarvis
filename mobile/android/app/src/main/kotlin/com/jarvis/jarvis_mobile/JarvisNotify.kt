package com.jarvis.jarvis_mobile

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.CalendarContract
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Reads new-message notifications from the apps the user picked, so Jarvis can
 * speak first. Message text is kept in memory only, never written to disk.
 */
class JarvisListener : NotificationListenerService() {
    override fun onListenerConnected() {
        NotifyStore.load(this)
        runCatching { activeNotifications }.getOrNull()?.forEach { NotifyStore.posted(this, it) }
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) = NotifyStore.posted(this, sbn)

    // Opened, swiped away, or read on another device: the user has seen it.
    override fun onNotificationRemoved(sbn: StatusBarNotification) = NotifyStore.removed(sbn.key)
}

/** Shared by the listener service and the app (same process, main thread). */
object NotifyStore {
    private const val PREFS = "jarvis_notify"
    private const val MAX = 200
    private const val GMAIL = "com.google.android.gm"

    var channel: MethodChannel? = null
    private var packages: Set<String> = emptySet()
    private val messages = ArrayList<MutableMap<String, Any?>>()
    private val lastTime = HashMap<String, Long>()
    private val replies = HashMap<String, Notification.Action>()

    fun load(c: Context) {
        packages = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getStringSet("packages", emptySet())!!.toSet()
    }

    /** Empty [pkgs] = feature off: forget everything and capture nothing. */
    fun configure(c: Context, pkgs: Set<String>) {
        packages = pkgs
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putStringSet("packages", pkgs).apply()
        messages.removeAll { it["pkg"] !in pkgs }
        if (pkgs.isEmpty()) { lastTime.clear(); replies.clear() }
    }

    fun all(): List<Map<String, Any?>> = messages.map { it.toMap() }

    fun posted(c: Context, sbn: StatusBarNotification) {
        if (sbn.packageName !in packages) return
        val n = sbn.notification
        if (n.flags and (Notification.FLAG_GROUP_SUMMARY or Notification.FLAG_ONGOING_EVENT) != 0) return
        val x = n.extras
        val key = sbn.key
        n.actions?.firstOrNull { a -> a.remoteInputs?.any { it.allowFreeFormInput } == true }
            ?.let { replies[key] = it }

        val title = x.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val since = lastTime[key] ?: 0L
        var newest = since
        val found = ArrayList<Triple<String, String, Long>>() // sender, text, time
        var group = false
        var chat = title
        val parcels = x.getParcelableArray(Notification.EXTRA_MESSAGES)
        if (Build.VERSION.SDK_INT >= 28 && parcels != null) {
            group = x.getBoolean(Notification.EXTRA_IS_GROUP_CONVERSATION)
            chat = (x.getCharSequence(Notification.EXTRA_CONVERSATION_TITLE)?.toString() ?: title)
                .replace(Regex("""\s*\(\d+ (new )?messages?\)\s*$"""), "")
            for (m in Notification.MessagingStyle.Message.getMessagesFromBundleArray(parcels)) {
                // No sender = written by the user.
                val who = m.senderPerson?.name?.toString() ?: continue
                val text = m.text?.toString() ?: continue
                if (m.timestamp > since) found.add(Triple(who, text, m.timestamp))
                newest = maxOf(newest, m.timestamp)
            }
        } else if (sbn.packageName == GMAIL || n.category == Notification.CATEGORY_MESSAGE ||
            n.category == Notification.CATEGORY_EMAIL) {
            val text = (x.getCharSequence(Notification.EXTRA_BIG_TEXT)
                ?: x.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty()
            if (text.isNotBlank() && sbn.postTime > since &&
                messages.none { it["key"] == key && it["text"] == text }) {
                found.add(Triple(title, text, sbn.postTime))
                newest = sbn.postTime
            }
        }
        if (found.isEmpty()) return
        lastTime[key] = newest
        val label = try {
            c.packageManager.getApplicationLabel(
                c.packageManager.getApplicationInfo(sbn.packageName, 0)).toString()
        } catch (_: PackageManager.NameNotFoundException) { sbn.packageName }
        // Give the app (and the on-device model) time to react with the screen off.
        (c.getSystemService(Context.POWER_SERVICE) as PowerManager)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "jarvis:message").acquire(60_000)
        for ((who, text, time) in found) {
            val m = mutableMapOf<String, Any?>(
                "key" to key, "pkg" to sbn.packageName, "app" to label, "sender" to who,
                "chat" to chat, "group" to group, "text" to text.take(500), "time" to time,
                "seen" to false, "canReply" to replies.containsKey(key))
            messages.add(m)
            if (messages.size > MAX) messages.removeAt(0)
            channel?.invokeMethod("message", m.toMap())
        }
    }

    fun removed(key: String) {
        var any = false
        for (m in messages) if (m["key"] == key && m["seen"] == false) { m["seen"] = true; any = true }
        if (any) channel?.invokeMethod("seen", key)
    }

    /** Uses the notification's own Reply button. Null = handed over, else why not. */
    fun reply(c: Context, key: String, text: String): String? {
        val a = replies[key] ?: return "that message can no longer be replied to from here"
        val results = Bundle()
        a.remoteInputs.filter { it.allowFreeFormInput }.forEach { results.putCharSequence(it.resultKey, text) }
        val i = Intent()
        RemoteInput.addResultsToIntent(a.remoteInputs, i, results)
        return try {
            a.actionIntent.send(c, 0, i)
            null
        } catch (_: PendingIntent.CanceledException) {
            replies.remove(key)
            "that notification has expired"
        }
    }
}

/** Dart side of "speak first": messages, replies, calendar, is-now-a-good-time. */
class NotifyBridge(private val activity: Activity, messenger: BinaryMessenger) {
    private val am = activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var focus: AudioFocusRequest? = null
    private val channel = MethodChannel(messenger, "jarvis/notify")

    init {
        NotifyStore.load(activity)
        NotifyStore.channel = channel
        channel.setMethodCallHandler { call, r ->
            try {
                when (call.method) {
                    "configure" -> {
                        NotifyStore.configure(activity.applicationContext,
                            call.argument<List<String>>("packages")!!.toSet())
                        r.success(null)
                    }
                    "all" -> r.success(NotifyStore.all())
                    "reply" -> r.success(NotifyStore.reply(activity.applicationContext,
                        call.argument<String>("key")!!, call.argument<String>("text")!!))
                    "status" -> r.success(status())
                    "duck" -> { duck(call.argument<Boolean>("on") == true); r.success(null) }
                    "hasAccess" -> r.success(hasAccess())
                    "openAccess" -> {
                        activity.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
                        r.success(null)
                    }
                    "hasCalendar" -> r.success(hasCalendar())
                    "askCalendar" -> {
                        activity.requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), 7301)
                        r.success(null)
                    }
                    "events" -> r.success(if (hasCalendar()) events(
                        call.argument<Number>("from")!!.toLong(), call.argument<Number>("to")!!.toLong()) else null)
                    else -> r.notImplemented()
                }
            } catch (t: Throwable) {
                r.error("notify", t.toString(), null)
            }
        }
    }

    fun destroy() {
        duck(false)
        if (NotifyStore.channel === channel) NotifyStore.channel = null
    }

    private fun hasAccess() = Settings.Secure.getString(
        activity.contentResolver, "enabled_notification_listeners").orEmpty()
        .split(":").any { it.startsWith(activity.packageName + "/") }

    private fun hasCalendar() = activity.checkSelfPermission(Manifest.permission.READ_CALENDAR) ==
        PackageManager.PERMISSION_GRANTED

    private fun status(): Map<String, Any?> {
        val headset = setOf(
            AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLE_HEADSET)
        // Same device list the voice output picks from, so "headset" is where
        // the speech really goes.
        val devices = if (Build.VERSION.SDK_INT >= 31) am.availableCommunicationDevices
            else am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).toList()
        val nm = activity.getSystemService(NotificationManager::class.java)
        return mapOf(
            "silent" to (am.ringerMode != AudioManager.RINGER_MODE_NORMAL),
            "dnd" to (nm.currentInterruptionFilter > NotificationManager.INTERRUPTION_FILTER_ALL),
            "call" to (am.mode == AudioManager.MODE_IN_CALL || am.mode == AudioManager.MODE_RINGTONE),
            "voip" to (am.mode == AudioManager.MODE_IN_COMMUNICATION),
            "headset" to devices.any { it.type in headset },
            "inUse" to ((activity.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive &&
                !activity.getSystemService(KeyguardManager::class.java).isKeyguardLocked),
        )
    }

    /** Lower music while Jarvis speaks. */
    private fun duck(on: Boolean) {
        focus?.let { am.abandonAudioFocusRequest(it) }
        focus = null
        if (!on) return
        focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
            .setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANT)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .build().also { am.requestAudioFocus(it) }
    }

    private fun events(from: Long, to: Long): List<Map<String, Any?>> {
        val uri = CalendarContract.Instances.CONTENT_URI.buildUpon().also {
            ContentUris.appendId(it, from)
            ContentUris.appendId(it, to)
        }.build()
        val out = ArrayList<Map<String, Any?>>()
        activity.contentResolver.query(uri, arrayOf(
            CalendarContract.Instances.EVENT_ID, CalendarContract.Instances.TITLE,
            CalendarContract.Instances.BEGIN, CalendarContract.Instances.END,
            CalendarContract.Instances.EVENT_LOCATION, CalendarContract.Instances.ALL_DAY,
        ), "${CalendarContract.Instances.VISIBLE} = 1", null, "${CalendarContract.Instances.BEGIN} ASC")?.use { c ->
            while (c.moveToNext() && out.size < 30) out.add(mapOf(
                "id" to c.getLong(0), "title" to (c.getString(1) ?: "Untitled event"),
                "begin" to c.getLong(2), "end" to c.getLong(3),
                "location" to c.getString(4).orEmpty(), "allDay" to (c.getInt(5) == 1)))
        }
        return out
    }
}
