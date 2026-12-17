package com.jarvis.jarvis_mobile

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.AlarmClock
import android.provider.CalendarContract
import android.provider.ContactsContract
import android.provider.MediaStore
import android.telephony.SmsManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.time.LocalDateTime
import java.time.ZoneId

/**
 * Phone actions for the LLM tools, via standard Android intents.
 * Every method returns {ok: Boolean, message: String, ...}. Permissions
 * (CALL_PHONE, READ_CONTACTS, SEND_SMS) are requested from Dart beforehand.
 */
class PhoneActions(private val activity: Activity, messenger: BinaryMessenger) {
    private val pm: PackageManager = activity.packageManager

    init {
        MethodChannel(messenger, "jarvis/actions").setMethodCallHandler { call, result ->
            val a = { k: String -> call.argument<Any>(k) }
            val r: Map<String, Any?> = try {
                when (call.method) {
                    "contacts" -> contacts()
                    "call" -> call(a("number") as String)
                    "sms" -> sms(a("number") as String, a("text") as String)
                    "whatsapp" -> whatsapp(a("number") as String?, a("text") as String)
                    "openApp" -> openApp(a("name") as String)
                    "openUrl" -> openUrl(a("url") as String)
                    "navigate" -> navigate(a("destination") as String, a("mode") as String? ?: "d")
                    "alarm" -> alarm((a("hour") as Number).toInt(), (a("minute") as Number).toInt(), a("label") as String? ?: "")
                    "timer" -> timer((a("seconds") as Number).toInt(), a("label") as String? ?: "")
                    "calendar" -> calendar(a("title") as String, a("start") as String,
                        (a("minutes") as Number?)?.toInt() ?: 60, a("location") as String? ?: "")
                    "playMedia" -> playMedia(a("query") as String, (a("app") as String?) ?: "",
                        a("videoId") as String?)
                    else -> { result.notImplemented(); return@setMethodCallHandler }
                }
            } catch (e: SecurityException) {
                fail("permission denied: ${e.message}")
            } catch (e: ActivityNotFoundException) {
                fail("no app on this phone can handle that")
            } catch (e: Exception) {
                fail("${e.javaClass.simpleName}: ${e.message}")
            }
            result.success(r)
        }
    }

    private fun ok(msg: String, extra: Map<String, Any?> = emptyMap()) = mapOf("ok" to true, "message" to msg) + extra
    private fun fail(msg: String) = mapOf("ok" to false, "message" to msg)

    private fun launch(i: Intent) {
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(i)
    }

    // ------------------------------------------------------------ contacts

    /** All of them: choosing the right one happens in contact_match.dart. */
    private fun contacts(): Map<String, Any?> {
        val proj = arrayOf(
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER,
            ContactsContract.CommonDataKinds.Phone.TYPE,
            ContactsContract.CommonDataKinds.Phone.LABEL,
            ContactsContract.CommonDataKinds.Phone.IS_SUPER_PRIMARY,
            ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
        )
        val out = mutableListOf<Map<String, Any?>>()
        val seen = HashSet<String>()
        activity.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI, proj,
            null, null,
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC"
        )?.use { c ->
            while (c.moveToNext() && out.size < 10000) {
                val name = c.getString(0) ?: continue
                val number = c.getString(1) ?: continue
                val key = c.getString(5) + "|" + number.filter { it.isDigit() || it == '+' }
                if (!seen.add(key)) continue
                val label = ContactsContract.CommonDataKinds.Phone.getTypeLabel(
                    activity.resources, c.getInt(2), c.getString(3) ?: ""
                ).toString()
                out.add(mapOf("id" to c.getString(5), "name" to name, "number" to number, "label" to label,
                    "primary" to (c.getInt(4) == 1)))
            }
        }
        return ok("${out.size} contact numbers read", mapOf("contacts" to out))
    }

    // --------------------------------------------------------- calls / sms

    private fun call(number: String): Map<String, Any?> {
        launch(Intent(Intent.ACTION_CALL, Uri.parse("tel:" + Uri.encode(number))))
        return ok("calling $number")
    }

    @Suppress("DEPRECATION")
    private fun sms(number: String, text: String): Map<String, Any?> {
        val mgr = if (android.os.Build.VERSION.SDK_INT >= 31)
            activity.getSystemService(SmsManager::class.java) else SmsManager.getDefault()
        val parts = mgr.divideMessage(text)
        mgr.sendMultipartTextMessage(number, null, parts, null, null)
        return ok("SMS sent to $number")
    }

    private fun whatsapp(number: String?, text: String): Map<String, Any?> {
        // WhatsApp needs the country code: without it "98765…" is read as +98.
        val tm = activity.getSystemService(android.telephony.TelephonyManager::class.java)
        val country = tm.simCountryIso.ifEmpty { tm.networkCountryIso }
            .ifEmpty { java.util.Locale.getDefault().country }.uppercase()
        val full = number?.let {
            android.telephony.PhoneNumberUtils.formatNumberToE164(it, country) ?: it
        }
        val digits = full?.filter { it.isDigit() } ?: ""
        val url = if (digits.isNotEmpty())
            "https://api.whatsapp.com/send?phone=$digits&text=${Uri.encode(text)}"
        else "https://api.whatsapp.com/send?text=${Uri.encode(text)}"
        val i = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        for (pkg in listOf("com.whatsapp", "com.whatsapp.w4b")) {
            if (installed(pkg)) { i.setPackage(pkg); break }
        }
        launch(i)
        return ok("WhatsApp opened with the message filled in — the user taps send")
    }

    // ---------------------------------------------------------------- apps

    private fun installed(pkg: String) = try {
        pm.getPackageInfo(pkg, 0); true
    } catch (e: PackageManager.NameNotFoundException) { false }

    private fun openApp(name: String): Map<String, Any?> {
        val q = name.lowercase().replace(" ", "")
        val apps = pm.queryIntentActivities(
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER), 0
        ).map { it.loadLabel(pm).toString() to it.activityInfo.packageName }
        fun norm(s: String) = s.lowercase().replace(" ", "")
        val best = apps.firstOrNull { norm(it.first) == q }
            ?: apps.firstOrNull { norm(it.first).startsWith(q) }
            ?: apps.firstOrNull { norm(it.first).contains(q) }
            ?: apps.firstOrNull { it.second.lowercase().contains(q) }
        if (best == null) {
            val near = apps.map { it.first }.filter { l ->
                q.length >= 3 && norm(l).any { ch -> q.contains(ch) } && norm(l).take(2) == q.take(2)
            }.take(8)
            return fail("no installed app called \"$name\"" +
                if (near.isNotEmpty()) ". Similar: ${near.joinToString()}" else "")
        }
        val i = pm.getLaunchIntentForPackage(best.second) ?: return fail("${best.first} can't be launched")
        launch(i)
        return ok("opened ${best.first}")
    }

    private fun openUrl(url: String): Map<String, Any?> {
        val i = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        if (installed("com.android.chrome")) i.setPackage("com.android.chrome")
        launch(i)
        return ok("opened $url" + if (i.`package` != null) " in Chrome" else "")
    }

    private fun navigate(dest: String, mode: String): Map<String, Any?> {
        val i = Intent(Intent.ACTION_VIEW,
            Uri.parse("google.navigation:q=${Uri.encode(dest)}&mode=$mode"))
        if (installed("com.google.android.apps.maps")) {
            i.setPackage("com.google.android.apps.maps")
            launch(i)
        } else {
            launch(Intent(Intent.ACTION_VIEW, Uri.parse("geo:0,0?q=${Uri.encode(dest)}")))
        }
        return ok("navigation to $dest started")
    }

    // -------------------------------------------------------- clock / calendar

    private fun alarm(hour: Int, minute: Int, label: String): Map<String, Any?> {
        launch(Intent(AlarmClock.ACTION_SET_ALARM).apply {
            putExtra(AlarmClock.EXTRA_HOUR, hour)
            putExtra(AlarmClock.EXTRA_MINUTES, minute)
            if (label.isNotBlank()) putExtra(AlarmClock.EXTRA_MESSAGE, label)
            putExtra(AlarmClock.EXTRA_SKIP_UI, true)
        })
        return ok("alarm set for %02d:%02d".format(hour, minute))
    }

    private fun timer(seconds: Int, label: String): Map<String, Any?> {
        launch(Intent(AlarmClock.ACTION_SET_TIMER).apply {
            putExtra(AlarmClock.EXTRA_LENGTH, seconds)
            if (label.isNotBlank()) putExtra(AlarmClock.EXTRA_MESSAGE, label)
            putExtra(AlarmClock.EXTRA_SKIP_UI, true)
        })
        return ok("timer set for $seconds seconds")
    }

    private fun calendar(title: String, start: String, minutes: Int, location: String): Map<String, Any?> {
        val t = LocalDateTime.parse(start).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli()
        launch(Intent(Intent.ACTION_INSERT).apply {
            data = CalendarContract.Events.CONTENT_URI
            putExtra(CalendarContract.Events.TITLE, title)
            putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, t)
            putExtra(CalendarContract.EXTRA_EVENT_END_TIME, t + minutes * 60_000L)
            if (location.isNotBlank()) putExtra(CalendarContract.Events.EVENT_LOCATION, location)
        })
        return ok("calendar opened with the event filled in — the user taps save")
    }

    private val ytPkg = "com.google.android.youtube"
    private val ytMusicPkg = "com.google.android.apps.youtube.music"
    private val spotifyPkg = "com.spotify.music"

    /** Search-and-play inside one app (Spotify / YouTube Music start playback). */
    private fun playFromSearch(pkg: String, query: String): Boolean = try {
        launch(Intent(MediaStore.INTENT_ACTION_MEDIA_PLAY_FROM_SEARCH).apply {
            setPackage(pkg)
            putExtra(android.app.SearchManager.QUERY, query)
            putExtra(MediaStore.EXTRA_MEDIA_FOCUS, "vnd.android.cursor.item/*")
        })
        true
    } catch (e: ActivityNotFoundException) { false }

    /** Opening a specific video auto-plays it (a search page does not). */
    private fun playVideo(pkg: String, url: String): Boolean = try {
        launch(Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply { if (installed(pkg)) setPackage(pkg) })
        true
    } catch (e: ActivityNotFoundException) { false }

    /**
     * Open a YouTube video in an app — never the browser if any app can play
     * it. Returns the package used, or null if only a browser could open it.
     */
    private fun openYouTubeVideo(id: String): String? {
        val watch = Uri.parse("https://www.youtube.com/watch?v=$id")
        // 1. The official app.
        if (installed(ytPkg)) {
            try { launch(Intent(Intent.ACTION_VIEW, watch).setPackage(ytPkg)); return ytPkg }
            catch (e: ActivityNotFoundException) {}
        }
        // 2. vnd.youtube: is only handled by YouTube apps (incl. variants).
        try {
            val i = Intent(Intent.ACTION_VIEW, Uri.parse("vnd.youtube:$id"))
            val h = pm.resolveActivity(i, 0)
            if (h != null) { launch(i); return h.activityInfo?.packageName ?: "vnd.youtube" }
        } catch (e: ActivityNotFoundException) {}
        // 3. Any non-browser app that opens YouTube links.
        val browsers = pm.queryIntentActivities(
            Intent(Intent.ACTION_VIEW, Uri.parse("https://example.com")), 0)
            .map { it.activityInfo.packageName }.toSet()
        val apps = pm.queryIntentActivities(Intent(Intent.ACTION_VIEW, watch), 0)
            .map { it.activityInfo.packageName }.filter { it !in browsers }
        apps.firstOrNull()?.let { pkg ->
            try { launch(Intent(Intent.ACTION_VIEW, watch).setPackage(pkg)); return pkg }
            catch (e: ActivityNotFoundException) {}
        }
        // 4. YouTube Music plays the same id.
        if (installed(ytMusicPkg) &&
            playVideo(ytMusicPkg, "https://music.youtube.com/watch?v=$id")) return ytMusicPkg
        return null
    }

    /**
     * app: "" (auto) | youtube | youtube_music | spotify.
     * videoId: top YouTube result, looked up by the Dart side.
     */
    private fun playMedia(query: String, app: String, videoId: String?): Map<String, Any?> {
        val q = "\"$query\""
        // Any other music app (Admin → "Play media with" → package name).
        if (app.startsWith("pkg:")) {
            val pkg = app.removePrefix("pkg:")
            if (!installed(pkg)) return fail("$pkg is not installed")
            if (playFromSearch(pkg, query)) return ok("playing $q in $pkg")
            return fail("$pkg doesn't support play-from-search; try YouTube or Spotify in Admin")
        }
        when (app) {
            "spotify" -> {
                if (!installed(spotifyPkg)) return fail("Spotify is not installed")
                if (playFromSearch(spotifyPkg, query)) return ok("playing $q on Spotify")
                return fail("Spotify didn't accept the request")
            }
            "youtube_music" -> {
                if (!installed(ytMusicPkg)) return fail("YouTube Music is not installed")
                if (videoId != null && playVideo(ytMusicPkg, "https://music.youtube.com/watch?v=$videoId"))
                    return ok("playing $q on YouTube Music")
                if (playFromSearch(ytMusicPkg, query)) return ok("playing $q on YouTube Music")
                return fail("YouTube Music didn't accept the request")
            }
        }
        // YouTube (default): opening the exact video in an app auto-plays it.
        if (videoId != null) openYouTubeVideo(videoId)?.let { return ok("playing $q on YouTube ($it)") }
        // Lookup failed: show the results in the YouTube app, not Chrome.
        if (installed(ytPkg)) {
            try {
                launch(Intent(Intent.ACTION_SEARCH).setPackage(ytPkg).putExtra("query", query))
                return ok("couldn't auto-play; opened YouTube search for $q — tell the user to tap a result")
            } catch (e: ActivityNotFoundException) {}
            if (playVideo(ytPkg, "https://www.youtube.com/results?search_query=${Uri.encode(query)}"))
                return ok("couldn't auto-play; opened YouTube search for $q — tell the user to tap a result")
        }
        openUrl("https://www.youtube.com/results?search_query=${Uri.encode(query)}")
        return ok("YouTube app not found; opened YouTube search results for $q in the browser")
    }
}
