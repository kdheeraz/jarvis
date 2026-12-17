package com.jarvis.jarvis_mobile

import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicLong

/**
 * Streaming float-PCM player for Jarvis's voice.
 *
 * - USAGE_VOICE_COMMUNICATION so the platform AEC uses this stream as its
 *   echo reference (mic is opened with VOICE_COMMUNICATION by `record`).
 * - Audio is written in 40 ms slices from a writer thread, so flush() takes
 *   effect within one slice — the same trick that fixed barge-in on desktop.
 * - Voice-communication audio defaults to the EARPIECE, so routing is set
 *   explicitly: wired/USB/Bluetooth headset if present, else loudspeaker
 *   (or earpiece when speakerphone is off). Uses setCommunicationDevice on
 *   Android 12+, where the old isSpeakerphoneOn flag is unreliable.
 */
class MainActivity : FlutterActivity() {
    private var track: AudioTrack? = null
    private var rate = 22050
    private val queue = LinkedBlockingQueue<FloatArray>()
    private val queuedFrames = AtomicLong(0)
    private val writtenFrames = AtomicLong(0)
    @Volatile private var generation = 0L
    @Volatile private var headBase = 0L
    private var writer: Thread? = null
    private var wantSpeaker = true
    private var stt: AndroidStt? = null
    private var llm: LocalLlm? = null
    private var llmInitError: String? = null
    private val am by lazy { getSystemService(Context.AUDIO_SERVICE) as AudioManager }
    private var assistChannel: MethodChannel? = null
    private var notify: NotifyBridge? = null
    /**
     * Opened as the assistant before Dart asked: delivered on "pending".
     * "overlay" = summoned over another app (show just the orb),
     * "full" = summoned while Jarvis was already on screen.
     */
    @Volatile private var assistPending: String? = null
    /** Not on screen since the last onStop (onNewIntent comes before onResume). */
    private var wasStopped = true

    // Transparent window: in orb mode the app behind stays visible.
    override fun getBackgroundMode() = BackgroundMode.transparent

    override fun onStop() {
        super.onStop()
        wasStopped = true
    }

    override fun onResume() {
        super.onResume()
        wasStopped = false
    }

    private fun isAssist(i: Intent?) =
        i?.action == Intent.ACTION_ASSIST || i?.action == Intent.ACTION_VOICE_COMMAND

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (isAssist(intent)) {
            val mode = if (wasStopped) "overlay" else "full"
            assistPending = mode
            assistChannel?.invokeMethod("assist", mode)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Volume keys control Jarvis's voice (call stream), not media.
        volumeControlStream = AudioManager.STREAM_VOICE_CALL
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        stt = AndroidStt(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        PhoneActions(this, flutterEngine.dartExecutor.binaryMessenger)
        notify = NotifyBridge(this, flutterEngine.dartExecutor.binaryMessenger)
        // Never let the on-device LLM runtime take the app down at launch.
        llm = try {
            LocalLlm(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        } catch (t: Throwable) {
            android.util.Log.e("Jarvis", "LocalLlm init failed", t)
            llmInitError = t.toString()
            null
        }
        if (isAssist(intent)) assistPending = "overlay"
        assistChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jarvis/assist").apply {
            setMethodCallHandler { call, r ->
                when (call.method) {
                    "pending" -> {
                        r.success(assistPending)
                        assistPending = null
                    }
                    "peek" -> r.success(assistPending)
                    // Orb done: go back to whatever app was underneath.
                    "dismiss" -> r.success(moveTaskToBack(true))
                    else -> r.notImplemented()
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jarvis/wake")
            .setMethodCallHandler { call, r ->
                when (call.method) {
                    "startService" -> {
                        try {
                            startForegroundService(Intent(this, WakeService::class.java))
                            r.success(true)
                        } catch (t: Throwable) {
                            r.error("service", t.toString(), null)
                        }
                    }
                    "stopService" -> {
                        stopService(Intent(this, WakeService::class.java))
                        r.success(true)
                    }
                    "wake" -> {
                        WakeService.wake(applicationContext)
                        r.success(null)
                    }
                    "canOverlay" -> r.success(android.provider.Settings.canDrawOverlays(this))
                    "requestOverlay" -> {
                        startActivity(
                            Intent(
                                android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                android.net.Uri.parse("package:$packageName"),
                            )
                        )
                        r.success(null)
                    }
                    else -> r.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jarvis/llm/boot")
            .setMethodCallHandler { _, r -> r.success(llmInitError) }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jarvis/audio")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        start(call.argument<Int>("sampleRate") ?: 22050)
                        result.success(null)
                    }
                    "write" -> {
                        val pcm = call.argument<FloatArray>("pcm")
                        if (pcm != null) enqueue(pcm)
                        result.success(null)
                    }
                    "flush" -> {
                        flush()
                        result.success(null)
                    }
                    "pendingMs" -> result.success(pendingMs())
                    "route" -> {
                        wantSpeaker = call.argument<Boolean>("speaker") ?: true
                        result.success(applyRoute())
                    }
                    "stop" -> {
                        stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** Returns a short description of the chosen output, for the app log. */
    private fun applyRoute(): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = am.availableCommunicationDevices
            val headsetTypes = setOf(
                AudioDeviceInfo.TYPE_WIRED_HEADSET,
                AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                AudioDeviceInfo.TYPE_USB_HEADSET,
                AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
                AudioDeviceInfo.TYPE_BLE_HEADSET,
            )
            val target = devices.firstOrNull { it.type in headsetTypes }
                ?: if (wantSpeaker) devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER } else null
            return if (target != null) {
                val ok = am.setCommunicationDevice(target)
                "device type ${target.type} (${target.productName}) ok=$ok"
            } else {
                am.clearCommunicationDevice()
                "earpiece (default)"
            }
        } else {
            val headset = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                    it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
            }
            @Suppress("DEPRECATION")
            am.isSpeakerphoneOn = wantSpeaker && !headset
            return if (wantSpeaker && !headset) "speakerphone (legacy)" else "earpiece/headset (legacy)"
        }
    }

    private fun start(sampleRate: Int) {
        stop()
        rate = sampleRate
        val minBuf = AudioTrack.getMinBufferSize(
            rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_FLOAT
        )
        val t = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(maxOf(minBuf, rate * 4 / 5)) // ~200 ms
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        t.play()
        track = t
        headBase = 0L
        writtenFrames.set(0)
        writer = Thread({ writeLoop() }, "jarvis-audio").apply { start() }
    }

    private fun enqueue(pcm: FloatArray) {
        val slice = rate * 40 / 1000
        var i = 0
        while (i < pcm.size) {
            val end = minOf(i + slice, pcm.size)
            queue.put(pcm.copyOfRange(i, end))
            queuedFrames.addAndGet((end - i).toLong())
            i = end
        }
    }

    private fun writeLoop() {
        while (!Thread.currentThread().isInterrupted) {
            val chunk = try { queue.take() } catch (e: InterruptedException) { return }
            val gen = generation
            queuedFrames.addAndGet(-chunk.size.toLong())
            val t = track ?: return
            if (gen != generation) continue
            t.write(chunk, 0, chunk.size, AudioTrack.WRITE_BLOCKING)
            writtenFrames.addAndGet(chunk.size.toLong())
        }
    }

    private fun flush() {
        generation++
        queue.clear()
        queuedFrames.set(0)
        track?.let {
            it.pause()
            it.flush()
            it.play()
            headBase = it.playbackHeadPosition.toLong() and 0xffffffffL
        }
        writtenFrames.set(0)
    }

    private fun pendingMs(): Int {
        val t = track ?: return 0
        val played = (t.playbackHeadPosition.toLong() and 0xffffffffL) - headBase
        val inTrack = maxOf(0L, writtenFrames.get() - played)
        return ((inTrack + queuedFrames.get()) * 1000 / rate).toInt()
    }

    private fun stop() {
        writer?.interrupt()
        writer = null
        queue.clear()
        queuedFrames.set(0)
        track?.let {
            try { it.stop() } catch (_: IllegalStateException) {}
            it.release()
        }
        track = null
    }

    override fun onDestroy() {
        // Detection runs in this activity's Dart engine: without it the
        // "listening" notification would be a lie.
        stopService(Intent(this, WakeService::class.java))
        notify?.destroy()
        stop()
        stt?.destroy()
        llm?.destroy()
        // Don't leave other apps' calls forced onto the loudspeaker.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) am.clearCommunicationDevice()
        super.onDestroy()
    }
}
