import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'cloud_stt.dart';
import 'log.dart';
import 'model_files.dart';
import 'settings.dart';
import 'tts_worker.dart';

/// Native AudioTrack player (MainActivity.kt). Plays float PCM in small slices
/// with USAGE_VOICE_COMMUNICATION so the platform echo canceller can subtract
/// Jarvis's own voice from the mic, and flush() stops audio instantly.
class Player {
  static const _ch = MethodChannel('jarvis/audio');
  int _rate = 0;

  Future<void> ensure(int rate) async {
    if (_rate == rate) return;
    await _ch.invokeMethod('start', {'sampleRate': rate});
    _rate = rate;
  }

  Future<void> write(Float32List pcm) =>
      _ch.invokeMethod('write', {'pcm': pcm});
  Future<void> flush() => _ch.invokeMethod('flush');
  String _lastRoute = '';

  /// Pick the output device (speaker / headset / earpiece) natively.
  Future<void> route({required bool speaker}) async {
    final r =
        await _ch.invokeMethod<String>('route', {'speaker': speaker}) ?? '';
    if (r != _lastRoute) {
      _lastRoute = r;
      log('Audio route → $r');
    }
  }

  Future<int> pendingMs() async =>
      (await _ch.invokeMethod<int>('pendingMs')) ?? 0;
  Future<void> release() async {
    await _ch.invokeMethod('stop');
    _rate = 0;
  }
}

enum VoiceState { off, listening, thinking, speaking }

/// Android's SpeechRecognizer via AndroidStt.kt — one utterance per start().
class AndroidSpeech {
  static const _ch = MethodChannel('jarvis/stt');
  static const _ev = EventChannel('jarvis/stt/events');
  Stream<Map>? _events;

  Stream<Map> get events =>
      _events ??= _ev.receiveBroadcastStream().map((e) => e as Map);
  Future<bool> available({bool onDevice = false}) async =>
      (await _ch.invokeMethod<bool>('available', {'onDevice': onDevice})) ??
      false;
  Future<void> start(Settings s) => _ch.invokeMethod('start', {
    'lang': s.sttLanguage,
    'preferOffline': s.sttPreferOffline,
    'silenceMs': (s.vadMinSilence * 1000).round(),
    'muteBeep': s.sttMuteBeep,
    'onDevice': s.sttOnDevice,
  });

  /// Restore any streams muted to hide the recogniser beep.
  Future<void> release() => _ch.invokeMethod('release');
  Future<void> cancel() => _ch.invokeMethod('cancel');
  Future<void> stop() => _ch.invokeMethod('stop');
}

/// SpeechRecognizer error codes worth naming in the log.
const _sttErrors = {
  1: 'network timeout',
  2: 'network',
  3: 'audio',
  4: 'server',
  5: 'client',
  6: 'no speech',
  7: 'no match',
  8: 'busy',
  9: 'no permission',
  10: 'too many requests',
  11: 'server disconnected',
  12: 'language not supported',
  13: 'language unavailable',
  14: 'cannot check support',
  -1: 'start failed',
};

/// Speech loop. Two recognisers:
///  * android  — Google/Android SpeechRecognizer (default, best accuracy).
///    It owns the mic while you talk; while Jarvis speaks, our own
///    echo-cancelled mic + Silero VAD listens only for barge-in, then hands
///    the mic straight back to the recogniser.
///  * moonshine — fully offline: continuous mic → Silero VAD → Moonshine.
class VoiceEngine {
  VoiceEngine(this.settings);
  Settings settings;

  final state = ValueNotifier<VoiceState>(VoiceState.off);
  final level = ValueNotifier<double>(0); // mic level for the UI
  final partial = ValueNotifier<String>(''); // live transcript (android)
  void Function(String text)? onUtterance;
  void Function()? onBargeIn;

  so.VoiceActivityDetector? _vad;
  so.OfflineRecognizer? _asr;
  final tts = TtsWorker();
  final player = Player();
  final _rec = AudioRecorder();
  final _speech = AndroidSpeech();
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<Map>? _sttSub;

  final _pcm = <double>[];
  static const _window = 512; // silero window @16 kHz = 32 ms
  int _speechMs = 0;

  bool _voiceOn = false;
  bool _suspended = false; // app in background (other app / phone call)
  bool _sttActive = false;
  int _sttErrorsInRow = 0;
  bool get _android => settings.sttEngine == 'android';
  bool get _moonshine => settings.sttEngine == 'moonshine';
  bool get _ptt => settings.listenMode == 'ptt';
  bool get ptt => _ptt;

  // Push-to-talk: audio captured while the orb is held (own-mic engines).
  bool _pttHolding = false;
  final _pttBuf = <double>[];

  // Speech output queue — synthesised one sentence at a time.
  final _queue = <String>[];
  int _epoch = 0;
  bool _synthBusy = false;
  bool _replyOpen = false; // agent still streaming text
  Timer? _drainTimer;

  bool _ready = false;
  bool get ready => _ready;

  Future<void> init() async {
    so.initBindings();
    _buildVad();
    if (_moonshine) _buildAsr();
    await tts.start(_ttsParams());
    await player.ensure(tts.sampleRate);
    await player.route(speaker: settings.speakerphone);
    _sttSub = _speech.events.listen(_onSttEvent);
    _ready = true;
  }

  TtsParams _ttsParams() => TtsParams(
    ModelFiles.ttsDir,
    settings.ttsLengthScale,
    settings.ttsNoiseScale,
    settings.ttsNoiseW,
    settings.ttsThreads,
  );

  void _buildVad() {
    _vad?.free();
    _vad = so.VoiceActivityDetector(
      config: so.VadModelConfig(
        sileroVad: so.SileroVadModelConfig(
          model: ModelFiles.vad,
          threshold: settings.vadThreshold,
          minSilenceDuration: settings.vadMinSilence,
          minSpeechDuration: settings.vadMinSpeech,
          maxSpeechDuration: settings.vadMaxSpeech,
          windowSize: _window,
        ),
        numThreads: 1,
        debug: false,
      ),
      bufferSizeInSeconds: 60,
    );
  }

  void _buildAsr() {
    _asr?.free();
    final d = ModelFiles.sttDir;
    _asr = so.OfflineRecognizer(
      so.OfflineRecognizerConfig(
        model: so.OfflineModelConfig(
          moonshine: so.OfflineMoonshineModelConfig(
            preprocessor: '$d/preprocess.onnx',
            encoder: '$d/encode.int8.onnx',
            uncachedDecoder: '$d/uncached_decode.int8.onnx',
            cachedDecoder: '$d/cached_decode.int8.onnx',
          ),
          tokens: '$d/tokens.txt',
          numThreads: settings.sttThreads,
          debug: false,
        ),
      ),
    );
  }

  /// Apply changed admin settings.
  Future<void> applySettings(Settings s) async {
    final old = settings;
    settings = s;
    if (!_ready) return;
    final wasOn = _voiceOn;
    if (wasOn) await stopListening();
    _buildVad();
    if (_moonshine && (_asr == null || old.sttThreads != s.sttThreads)) {
      _buildAsr();
    }
    await tts.reconfigure(_ttsParams());
    await player.route(speaker: s.speakerphone);
    if (wasOn) await startListening();
    log('Voice settings applied (STT: ${s.sttEngine})');
  }

  // --------------------------------------------------------------- lifecycle

  Future<bool> startListening() async {
    if (_ptt) return true; // PTT uses pttDown / pttUp
    if (_voiceOn) return true;
    if (!await _rec.hasPermission()) {
      log('Microphone permission denied');
      return false;
    }
    if (_android && !await _speech.available(onDevice: settings.sttOnDevice)) {
      log(
        'Android ${settings.sttOnDevice ? 'on-device ' : ''}speech recognition '
        'unavailable — falling back to Moonshine',
      );
      settings.sttEngine = 'moonshine';
      _asr ?? _buildAsr();
    }
    if (settings.sttEngine == 'groq' && (settings.keys['groq'] ?? '').isEmpty) {
      log('Groq Whisper selected but no Groq key — falling back to Android');
      settings.sttEngine = 'android';
    }
    _voiceOn = true;
    _sttErrorsInRow = 0;
    if (_android) {
      await _listenAndroid();
    } else {
      await _startMic();
      state.value = VoiceState.listening;
    }
    log('Voice on (${settings.sttEngine})');
    return true;
  }

  Future<void> stopListening() async {
    _voiceOn = false;
    await _stopAndroid();
    await _speech.release();
    await _stopMic();
    interrupt();
    state.value = VoiceState.off;
    level.value = 0;
    partial.value = '';
  }

  // ------------------------------------------------------------ push-to-talk

  /// Orb pressed: cut Jarvis off and start capturing.
  Future<bool> pttDown() async {
    if (!await _rec.hasPermission()) {
      log('Microphone permission denied');
      return false;
    }
    // Mark the hold first: interrupt() → _backToListening() must not drop us
    // back to idle while the orb is down.
    _pttHolding = true;
    _voiceOn = true;
    onBargeIn?.call(); // cancel any reply in progress
    interrupt();
    partial.value = '';
    state.value = VoiceState.listening;
    if (_android) {
      await _stopAndroid();
      await _listenAndroid();
    } else {
      _pttBuf.clear();
      await _startMic();
    }
    return true;
  }

  /// Orb released: finish the utterance and send it.
  Future<void> pttUp() async {
    if (!_pttHolding) return;
    _pttHolding = false;
    if (_android) {
      await _speech.stop(); // the final result arrives as an event
      return;
    }
    await _stopMic();
    level.value = 0;
    final samples = Float32List.fromList(_pttBuf);
    _pttBuf.clear();
    if (samples.length < 16000 * 0.3) {
      _pttIdle();
      return;
    }
    await _transcribe(samples);
  }

  void _pttIdle() {
    _voiceOn = false;
    _sttActive = false;
    state.value = VoiceState.off;
    level.value = 0;
  }

  /// Background apps can't use the mic (and a phone call owns it anyway):
  /// release it but keep speaking whatever is queued.
  Future<void> suspendInput() async {
    if (_suspended) return;
    _suspended = true;
    await _stopAndroid();
    await _speech.release(); // never leave the user's media muted
    await _stopMic();
    level.value = 0;
    if (_voiceOn) log('Voice input paused (app in background)');
  }

  Future<void> resumeInput() async {
    if (!_suspended) return;
    _suspended = false;
    if (!_voiceOn) return;
    log('Voice input resumed');
    if (_ptt) return; // nothing to resume until the orb is pressed again
    final busy =
        state.value == VoiceState.speaking ||
        state.value == VoiceState.thinking;
    if (_android) {
      busy ? await _armBargeInMic() : await _listenAndroid();
    } else {
      await _startMic();
    }
  }

  // ------------------------------------------------------ Android recogniser

  bool _listenPending = false;

  Future<void> _listenAndroid() async {
    if (!_voiceOn || _suspended || !_android || _sttActive || _listenPending) {
      return;
    }
    _listenPending = true;
    try {
      await _stopMic(); // the recogniser needs the mic to itself
      if (!_voiceOn) return;
      partial.value = '';
      state.value = VoiceState.listening;
      _sttActive = true;
      await _speech.start(settings);
    } finally {
      _listenPending = false;
    }
  }

  Future<void> _stopAndroid() async {
    if (_sttActive) {
      _sttActive = false;
      await _speech.cancel();
    }
  }

  void _onSttEvent(Map e) {
    if (!_sttActive) return;
    switch (e['type']) {
      case 'rms':
        // Google reports roughly -2..10 dB.
        level.value = (((e['db'] as num).toDouble() + 2) / 12).clamp(0.0, 1.0);
      case 'partial':
        partial.value = e['text'] as String;
      case 'final':
        _sttActive = false;
        _sttErrorsInRow = 0;
        level.value = 0;
        final text = (e['text'] as String).trim();
        log('STT (android): "$text"');
        if (RegExp('[A-Za-z0-9\u0900-\u0DFF]').hasMatch(text)) {
          partial.value = text;
          state.value = VoiceState.thinking;
          onUtterance?.call(text);
          _armBargeInMic();
        } else if (_ptt) {
          _pttIdle();
        } else {
          _restartAndroidSoon(150);
        }
      case 'error':
        _sttActive = false;
        level.value = 0;
        final code = e['code'] as int;
        final quiet = code == 6 || code == 7; // silence / nothing recognised
        if (!quiet) {
          _sttErrorsInRow++;
          log(
            'STT error $code (${_sttErrors[code] ?? '?'}) ${e['text'] ?? ''}',
          );
        }
        if (_ptt) {
          _pttIdle(); // one shot: no automatic restart in push-to-talk
        } else if (code == 9) {
          stopListening();
        } else if (settings.sttOnDevice &&
            (code == 12 || code == 13 || code == 14)) {
          // No offline speech pack for this language: stay offline with Moonshine.
          log(
            'On-device recogniser has no model for this language — using Moonshine'
            '${code == 13 ? ' (Android is downloading the pack; try again later)' : ''}',
          );
          stopListening();
          settings.sttEngine = 'moonshine';
          _asr ?? _buildAsr();
          startListening();
        } else if (_sttErrorsInRow >= 6) {
          log('Too many recogniser errors — voice stopped');
          stopListening();
        } else {
          _restartAndroidSoon(quiet ? 100 : 400 * _sttErrorsInRow);
        }
    }
  }

  /// While Jarvis thinks (LLM / tool calls) or speaks, our echo-cancelled
  /// mic + VAD listens so you can cut in at any point.
  Future<void> _armBargeInMic() async {
    if (!_voiceOn || _suspended || _ptt || !settings.bargeIn) return;
    if (state.value != VoiceState.thinking &&
        state.value != VoiceState.speaking) {
      return;
    }
    await _stopAndroid();
    await _startMic();
  }

  void _restartAndroidSoon(int ms) {
    Future.delayed(Duration(milliseconds: ms), () {
      if (_voiceOn &&
          !_ptt &&
          _android &&
          state.value == VoiceState.listening &&
          !_sttActive) {
        _listenAndroid();
      }
    });
  }

  // ------------------------------------------------------- own mic + VAD

  Future<void> _startMic() async {
    if (_micSub != null || _suspended) return;
    final stream = await _rec.startStream(
      RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        echoCancel: settings.echoCancel,
        noiseSuppress: true,
        autoGain: false,
        androidConfig: const AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceCommunication,
          audioManagerMode: AudioManagerMode.modeInCommunication,
          speakerphone: false, // routing is handled natively (Player.route)
          manageBluetooth: true,
        ),
      ),
    );
    _vad!.reset();
    _pcm.clear();
    _speechMs = 0;
    _micSub = stream.listen(_onMic);
    // Starting the recorder switches the phone into call mode; re-route now.
    await player.route(speaker: settings.speakerphone);
  }

  Future<void> _stopMic() async {
    if (_micSub == null) return;
    await _micSub?.cancel();
    _micSub = null;
    await _rec.stop();
  }

  void _onMic(Uint8List bytes) {
    final bd = ByteData.sublistView(bytes);
    var peak = 0.0;
    for (var i = 0; i + 1 < bytes.length; i += 2) {
      final v = bd.getInt16(i, Endian.little) / 32768.0;
      _pcm.add(v);
      if (v.abs() > peak) peak = v.abs();
    }
    level.value = peak;

    if (_pttHolding) {
      _pttBuf.addAll(_pcm);
      _pcm.clear();
      return;
    }

    final busy =
        state.value == VoiceState.speaking ||
        state.value == VoiceState.thinking;

    while (_pcm.length >= _window) {
      final w = Float32List.fromList(_pcm.sublist(0, _window));
      _pcm.removeRange(0, _window);

      if (busy && !settings.bargeIn) continue; // half-duplex
      _vad!.acceptWaveform(w);

      if (state.value == VoiceState.speaking ||
          state.value == VoiceState.thinking) {
        // Barge-in on the RISING EDGE of sustained speech — don't wait for the
        // user to finish their sentence (lesson from the desktop fastrtc fix).
        _speechMs = _vad!.isDetected() ? _speechMs + 32 : 0;
        if (_speechMs >= settings.bargeInMs) {
          log('Barge-in while ${state.value.name} (${_speechMs}ms of speech)');
          _speechMs = 0;
          onBargeIn?.call();
          interrupt();
        }
      }
    }

    while (!_vad!.isEmpty()) {
      final seg = _vad!.front();
      _vad!.pop();
      // Android mode only uses this mic for barge-in; a segment that ended
      // while Jarvis was busy without triggering barge-in is echo/noise.
      if (_android || busy) continue;
      _transcribe(seg.samples);
    }
  }

  Future<void> _transcribe(Float32List samples) async {
    final epoch = _epoch;
    String text;
    try {
      if (settings.sttEngine == 'groq') {
        state.value = VoiceState.thinking; // uploading
        text = await transcribeGroq(samples, settings);
        if (epoch != _epoch) return; // interrupted meanwhile
      } else {
        _asr ?? _buildAsr();
        final sw = Stopwatch()..start();
        final st = _asr!.createStream();
        st.acceptWaveform(samples: samples, sampleRate: 16000);
        _asr!.decode(st);
        text = _asr!.getResult(st).text.trim();
        st.free();
        log(
          'STT (moonshine) ${(samples.length / 16000).toStringAsFixed(1)}s audio → ${sw.elapsedMilliseconds}ms: "$text"',
        );
      }
    } catch (e) {
      log('STT error: $e');
      text = '';
    }
    if (RegExp('[A-Za-z0-9\u0900-\u0DFF]').hasMatch(text)) {
      partial.value = text;
      state.value = VoiceState.thinking;
      onUtterance?.call(text);
    } else if (_ptt) {
      _pttIdle();
    } else if (state.value == VoiceState.thinking) {
      state.value = VoiceState.listening;
    }
  }

  // ------------------------------------------------------------------ output

  /// Called when the agent starts a reply.
  void beginReply() {
    _replyOpen = true;
    if (_voiceOn) state.value = VoiceState.thinking;
  }

  /// Queue a sentence to speak.
  void speak(String sentence) {
    _queue.add(sentence);
    _pump();
  }

  /// Called when the agent has finished streaming text.
  void endReply() {
    _replyOpen = false;
    _watchDrain();
  }

  Future<void> _pump() async {
    if (_synthBusy || _queue.isEmpty) return;
    _synthBusy = true;
    final epoch = _epoch;
    final text = _queue.removeAt(0);
    try {
      final sw = Stopwatch()..start();
      final pcm = await tts.synth(text);
      if (epoch != _epoch) return; // interrupted while synthesising
      log(
        'TTS ${sw.elapsedMilliseconds}ms for ${(pcm.length / tts.sampleRate).toStringAsFixed(1)}s: "${text.length > 40 ? '${text.substring(0, 40)}…' : text}"',
      );
      if (_voiceOn) {
        if (state.value != VoiceState.speaking) {
          state.value = VoiceState.speaking;
          // Android mode: our echo-cancelled mic listens for barge-in only
          // while Jarvis talks.
          if (_android) {
            await _armBargeInMic();
            if (epoch != _epoch) return;
          }
        }
      }
      _vad?.clear();
      await player.route(speaker: settings.speakerphone);
      await player.write(pcm);
    } catch (e) {
      if (epoch == _epoch) log('TTS error: $e');
    } finally {
      _synthBusy = false;
      if (epoch == _epoch) {
        _pump();
        _watchDrain();
      }
    }
  }

  /// Flip back to "listening" once all audio has actually played out.
  void _watchDrain() {
    _drainTimer?.cancel();
    _drainTimer = Timer.periodic(const Duration(milliseconds: 120), (t) async {
      if (_replyOpen || _synthBusy || _queue.isNotEmpty) return;
      if (await player.pendingMs() > 0) return;
      t.cancel();
      _speechMs = 0;
      _backToListening();
    });
  }

  void _backToListening() {
    if (!_voiceOn) return;
    if (_ptt) {
      if (!_pttHolding &&
          (state.value == VoiceState.speaking ||
              state.value == VoiceState.thinking)) {
        _pttIdle();
      }
      return;
    }
    if (state.value == VoiceState.speaking ||
        state.value == VoiceState.thinking ||
        (_android && !_sttActive)) {
      state.value = VoiceState.listening;
      if (_android) _listenAndroid();
    }
  }

  /// Stop talking right now: drop queued sentences and flush the audio track.
  void interrupt() {
    _epoch++;
    _queue.clear();
    _replyOpen = false;
    _drainTimer?.cancel();
    player.flush();
    _backToListening();
  }

  Future<void> dispose() async {
    await stopListening();
    await _sttSub?.cancel();
    tts.stop();
    await player.release();
    _vad?.free();
    _asr?.free();
  }
}
