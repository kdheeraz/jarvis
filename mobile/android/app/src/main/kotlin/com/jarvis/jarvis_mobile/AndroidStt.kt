package com.jarvis.jarvis_mobile

import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Thin bridge to Android's SpeechRecognizer (Google speech services on most
 * phones). One utterance per start(); Dart restarts it for hands-free mode.
 *
 * Events to Dart: {type: ready|begin|partial|final|error|end|rms, text?, code?, db?}
 */
class AndroidStt(private val ctx: Context, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var sink: EventChannel.EventSink? = null
    private val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager

    // Google's recogniser beeps on every start/stop (on the music,
    // notification or system stream depending on the phone). Mute those for
    // the session; Jarvis's own voice is on the call stream and unaffected.
    private val beepStreams = intArrayOf(
        AudioManager.STREAM_MUSIC, AudioManager.STREAM_NOTIFICATION, AudioManager.STREAM_SYSTEM
    )
    private val mutedByUs = mutableSetOf<Int>()
    private val unmuteRunnable = Runnable { unmuteNow() }

    private fun muteBeeps() {
        main.removeCallbacks(unmuteRunnable)
        for (st in beepStreams) {
            if (st in mutedByUs) continue
            try {
                if (!am.isStreamMute(st)) {
                    am.adjustStreamVolume(st, AudioManager.ADJUST_MUTE, 0)
                    mutedByUs.add(st)
                }
            } catch (_: SecurityException) { /* Do Not Disturb policy */ }
        }
    }

    /** Unmute shortly after the session ends so the stop beep is swallowed too. */
    private fun unmuteSoon() {
        main.removeCallbacks(unmuteRunnable)
        main.postDelayed(unmuteRunnable, 600)
    }

    private fun unmuteNow() {
        for (st in mutedByUs) {
            try { am.adjustStreamVolume(st, AudioManager.ADJUST_UNMUTE, 0) } catch (_: SecurityException) {}
        }
        mutedByUs.clear()
    }

    private var muteSession = false

    init {
        MethodChannel(messenger, "jarvis/stt").setMethodCallHandler { call, result ->
            when (call.method) {
                "available" -> result.success(
                    if (call.argument<Boolean>("onDevice") == true) onDeviceAvailable()
                    else SpeechRecognizer.isRecognitionAvailable(ctx))
                "start" -> {
                    start(
                        call.argument<String>("lang") ?: "",
                        call.argument<Boolean>("preferOffline") ?: false,
                        call.argument<Int>("silenceMs") ?: 1000,
                        call.argument<Boolean>("muteBeep") ?: true,
                        call.argument<Boolean>("onDevice") ?: false,
                    )
                    result.success(null)
                }
                "feedSupported" -> result.success(Build.VERSION.SDK_INT >= 33)
                "startFed" -> {
                    start(
                        call.argument<String>("lang") ?: "",
                        call.argument<Boolean>("preferOffline") ?: false,
                        call.argument<Int>("silenceMs") ?: 1000,
                        call.argument<Boolean>("muteBeep") ?: true,
                        call.argument<Boolean>("onDevice") ?: false,
                        fed = true,
                    )
                    result.success(null)
                }
                "feed" -> { feed(call.argument<ByteArray>("pcm")!!); result.success(null) }
                "endAudio" -> { closeFeed(); result.success(null) }
                "stop" -> { recognizer?.stopListening(); result.success(null) }
                "cancel" -> { cancel(); result.success(null) }
                "release" -> { main.post { unmuteNow() }; result.success(null) }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "jarvis/stt/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, events: EventChannel.EventSink?) { sink = events }
            override fun onCancel(args: Any?) { sink = null }
        })
    }

    private fun emit(m: Map<String, Any?>) {
        main.post { sink?.success(m) }
    }

    // ---- Android 13+: feed our own (echo-cancelled) mic audio, including the
    // words said before the recogniser was started, via EXTRA_AUDIO_SOURCE.
    private val feeder = java.util.concurrent.Executors.newSingleThreadExecutor()
    @Volatile private var feedOut: java.io.OutputStream? = null
    private var feedIn: android.os.ParcelFileDescriptor? = null

    private fun feed(pcm: ByteArray) {
        val out = feedOut ?: return
        feeder.execute { runCatching { out.write(pcm) }.onFailure { closeFeed() } }
    }

    private fun closeFeed() {
        // Capture both ends NOW: a new session may replace them before the
        // feeder thread runs (closing the new pipe made the recogniser deaf).
        val out = feedOut
        val inp = feedIn
        feedOut = null
        feedIn = null
        if (out == null && inp == null) return
        feeder.execute {
            runCatching { out?.close() }
            runCatching { inp?.close() }
        }
    }

    private fun cancel() {
        closeFeed()
        recognizer?.cancel()
        if (muteSession) unmuteSoon()
    }

    private var recognizerOnDevice = false
    private var lastIntent: Intent? = null

    /** Android 12+ can recognise fully on the phone (audio never leaves it). */
    private fun onDeviceAvailable(): Boolean = when {
        Build.VERSION.SDK_INT >= 33 -> SpeechRecognizer.isOnDeviceRecognitionAvailable(ctx)
        Build.VERSION.SDK_INT >= 31 -> true // no API to check on 12; errors 12/13 if missing
        else -> false
    }

    private fun ensureRecognizer(onDevice: Boolean): SpeechRecognizer {
        recognizer?.let { if (recognizerOnDevice == onDevice) return it; it.destroy() }
        recognizerOnDevice = onDevice
        val r = if (onDevice && Build.VERSION.SDK_INT >= 31)
            SpeechRecognizer.createOnDeviceSpeechRecognizer(ctx)
        else SpeechRecognizer.createSpeechRecognizer(ctx)
        r.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) = emit(mapOf("type" to "ready"))
            override fun onBeginningOfSpeech() = emit(mapOf("type" to "begin"))
            override fun onRmsChanged(rmsdB: Float) = emit(mapOf("type" to "rms", "db" to rmsdB.toDouble()))
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() = emit(mapOf("type" to "end"))
            override fun onError(error: Int) {
                closeFeed()
                if (muteSession) unmuteSoon()
                // Offline language pack missing: ask Android to fetch it (one-time).
                if (error == SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE && recognizerOnDevice &&
                    Build.VERSION.SDK_INT >= 33) {
                    lastIntent?.let { runCatching { recognizer?.triggerModelDownload(it) } }
                }
                emit(mapOf("type" to "error", "code" to error))
            }
            override fun onResults(results: Bundle?) {
                closeFeed()
                if (muteSession) unmuteSoon()
                val t = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                emit(mapOf("type" to "final", "text" to t))
            }
            override fun onPartialResults(partial: Bundle?) {
                val t = partial?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                if (t.isNotEmpty()) emit(mapOf("type" to "partial", "text" to t))
            }
            override fun onEvent(eventType: Int, params: Bundle?) {}
        })
        recognizer = r
        return r
    }

    private fun start(lang: String, preferOffline: Boolean, silenceMs: Int, muteBeep: Boolean, onDevice: Boolean,
                      fed: Boolean = false) {
        main.post {
            muteSession = muteBeep
            if (muteBeep) muteBeeps()
            val i = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, ctx.packageName)
                if (lang.isNotBlank()) putExtra(RecognizerIntent.EXTRA_LANGUAGE, lang)
                if (preferOffline || onDevice) putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
                // Honoured by Google's recogniser on many builds; ignored elsewhere.
                putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, silenceMs.toLong())
                putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, silenceMs.toLong())
                if (fed && Build.VERSION.SDK_INT >= 33) {
                    closeFeed()
                    val pipe = android.os.ParcelFileDescriptor.createPipe()
                    feedIn = pipe[0]
                    feedOut = android.os.ParcelFileDescriptor.AutoCloseOutputStream(pipe[1])
                    putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, pipe[0])
                    putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                    putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, android.media.AudioFormat.ENCODING_PCM_16BIT)
                    putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, 16000)
                }
            }
            try {
                lastIntent = i
                ensureRecognizer(onDevice).startListening(i)
            } catch (e: Exception) {
                emit(mapOf("type" to "error", "code" to -1, "text" to e.toString()))
            }
        }
    }

    fun destroy() {
        main.post { recognizer?.destroy(); recognizer = null; unmuteNow() }
    }
}
