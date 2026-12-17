import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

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

  bool? _feedSupported;

  /// Android 13+: the recogniser can take our own mic audio (EXTRA_AUDIO_SOURCE).
  Future<bool> feedSupported() async => _feedSupported ??=
      (await _ch.invokeMethod<bool>('feedSupported')) ?? false;
  Future<void> startFed(Settings s) => _ch.invokeMethod('startFed', {
    'lang': s.sttLanguage,
    'preferOffline': s.sttPreferOffline,
    'silenceMs': (s.vadMinSilence * 1000).round(),
    'muteBeep': false, // our mic stays on — nothing to beep
    'onDevice': s.sttOnDevice,
  });
  Future<void> feed(Uint8List pcm) => _ch.invokeMethod('feed', {'pcm': pcm});
  Future<void> endAudio() => _ch.invokeMethod('endAudio');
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
  bool _recognizerWorked = false; // on-device recogniser produced a result
  // Barge-in without losing words (Android 13+): our echo-cancelled mic keeps
  // the last ~1.5 s, and on barge-in that audio + the live mic stream are fed
  // straight into the recogniser instead of handing it the microphone.
  final _preroll = <Uint8List>[];
  int _prerollBytes = 0;
  static const _prerollMax = 16000 * 2 * 3 ~/ 2; // 1.5 s of 16 kHz PCM16
  bool _feedNext = false; // next recogniser session takes our audio
  bool _feeding = false; // currently streaming mic audio into it
  bool _feedBroken =
      false; // recogniser rejected fed audio: use the mic handoff
  bool _fedHeard = false; // fed session produced a partial/final
  bool _fedSession = false; // current recogniser session runs on fed audio
  String _fedText = ''; // latest live transcript of the fed session
  Timer? _fedQuiet; // live text stopped changing → you finished talking
  Timer? _fedDeadline; // stream closed but no final result → use live text

  /// Fed sessions only end when the stream does, and some recognisers then
  /// answer with nothing/an error. Close the stream once you pause, and if
  /// no final result comes, send the live transcript you already saw.
  void _armFedQuiet({bool first = false}) {
    _fedQuiet?.cancel();
    // Before the first live text, allow the recogniser time to warm up.
    final ms = first ? 4000 : (settings.vadMinSilence * 1000).round() + 700;
    _fedQuiet = Timer(Duration(milliseconds: ms), () => _endFed('pause'));
  }

  void _endFed(String why) {
    if (!_fedSession) return;
    _fedQuiet?.cancel();
    if (_feeding) {
      _feeding = false;
      log('Barge-in stream closed ($why)');
      _speech.endAudio();
    }
    _fedDeadline?.cancel();
    _fedDeadline = Timer(const Duration(milliseconds: 2500), () {
      if (!_fedSession || !_sttActive) return;
      log('Recogniser gave no final result — using live text');
      _speech.cancel();
      _finishFed(_fedText);
    });
  }

  /// Wraps up a fed session with [text] (the final, or the live transcript).
  void _finishFed(String text) {
    _fedSession = false;
    _feeding = false;
    _fedQuiet?.cancel();
    _fedDeadline?.cancel();
    _sttActive = false;
    level.value = 0;
    text = text.trim();
    log('STT (android, barge-in): "$text"');
    if (RegExp('[A-Za-z0-9\u0900-\u0DFF]').hasMatch(text)) {
      partial.value = text;
      state.value = VoiceState.thinking;
      onUtterance?.call(text);
      _armBargeInMic();
    } else {
      _restartAndroidSoon(150);
    }
  }

  /// Shown to the user when STT switches engines on its own.
  void Function(String message)? onEngineFallback;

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
  bool get suspended => _suspended;

  /// Called before Jarvis grabs the mic (the wake word must let go first).
  Future<void> Function()? beforeMic;

  /// Short rising chime: "I heard you".
  Future<void> chime() async {
    final r = tts.sampleRate;
    final n = (r * 0.18).round();
    final pcm = Float32List(n);
    for (var i = 0; i < n; i++) {
      final t = i / r;
      final f = t < 0.09 ? 880.0 : 1320.0;
      final env = math.min(1.0, math.min(i, n - i) / (r * 0.01));
      pcm[i] = 0.25 * env * math.sin(2 * math.pi * f * t);
    }
    await player.ensure(r);
    await player.write(pcm);
  }

  Future<void> init() async {
    unawaited(_speech.feedSupported().catchError((_) => false));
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
    await beforeMic?.call();
    if (_android &&
        settings.sttOnDevice &&
        !await _speech.available(onDevice: true)) {
      log(
        'No on-device recogniser — using Android\'s standard one (prefer offline)',
      );
      settings.sttOnDevice = false;
      settings.sttPreferOffline = true;
    }
    if (_android && !await _speech.available()) {
      log('Android speech recognition unavailable on this phone');
      return false;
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

  /// Opened as the phone's assistant: listen for one request right away.
  /// Push-to-talk: one press-free utterance (Android's recogniser ends it on
  /// silence). Hands-free: just turn voice on.
  Future<bool> assistListen() async {
    if (_ptt) {
      if (!_android) return false; // other engines need the orb held
      final ok = await pttDown();
      _pttHolding = false; // no release coming: end on silence
      return ok;
    }
    return startListening();
  }

  /// Orb pressed: cut Jarvis off and start capturing.
  Future<bool> pttDown() async {
    if (!await _rec.hasPermission()) {
      log('Microphone permission denied');
      return false;
    }
    await beforeMic?.call();
    // Mark the hold first: interrupt() → _backToListening() must not drop us
    // back to idle while the orb is down.
    _pttHolding = true;
    _voiceOn = true;
    onBargeIn?.call(); // cancel any reply in progress
    interrupt();
    partial.value = '';
    state.value = VoiceState.listening;
    if (_android) {
      if (settings.sttOnDevice && !await _speech.available(onDevice: true)) {
        log(
          'No on-device recogniser — using Android\'s standard one (prefer offline)',
        );
        settings.sttOnDevice = false;
        settings.sttPreferOffline = true;
      }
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
    await beforeMic?.call();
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
      if (_feedNext && _micSub != null) {
        _feedNext = false;
        partial.value = '';
        state.value = VoiceState.listening;
        _sttActive = true;
        _fedHeard = false;
        _fedSession = true;
        _fedText = '';
        await _speech.startFed(settings);
        // Words spoken before (and while) barge-in was detected.
        final pre = Uint8List(_prerollBytes);
        var off = 0;
        for (final b in _preroll) {
          pre.setAll(off, b);
          off += b.length;
        }
        _preroll.clear();
        _prerollBytes = 0;
        _feeding = true;
        _armFedQuiet(first: true);
        await _speech.feed(pre);
        log(
          'Barge-in: feeding the recogniser our mic audio (with 1.5 s pre-roll)',
        );
        return;
      }
      _feedNext = false;
      _feeding = false;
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
    _feeding = false;
    _fedSession = false;
    _fedQuiet?.cancel();
    _fedDeadline?.cancel();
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
        _recognizerWorked = true;
        _fedHeard = true;
        partial.value = e['text'] as String;
        if (_fedSession) {
          _fedText = e['text'] as String;
          if (_feeding) _armFedQuiet();
        }
      case 'final':
        if (_fedSession) {
          final t = (e['text'] as String).trim();
          _finishFed(t.isNotEmpty ? t : _fedText);
          return;
        }
        _feeding = false;
        _sttActive = false;
        _sttErrorsInRow = 0;
        _recognizerWorked = true;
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
        if (_fedSession && _fedText.trim().isNotEmpty) {
          log('Recogniser error ${e['code']} after live text — using it');
          _finishFed(_fedText);
          return;
        }
        _fedSession = false;
        _fedQuiet?.cancel();
        _fedDeadline?.cancel();
        if (_feeding && !_fedHeard && e['code'] != 6 && e['code'] != 7) {
          _feedBroken = true;
          log(
            'Recogniser rejected fed audio (code ${e['code']}) — using mic handoff',
          );
        }
        final wasFed = _feeding;
        _feeding = false;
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
        final noOfflinePack = code == 12 || code == 13 || code == 14;
        if (settings.sttOnDevice &&
            !quiet &&
            code != 9 &&
            !wasFed &&
            (noOfflinePack || !_recognizerWorked)) {
          // Strict on-device recogniser missing / no pack for this language:
          // use Android's regular recogniser (preferring its offline model)
          // and redo this press / listening session with it.
          log(
            'On-device recogniser failed (code $code) — using Android\'s '
            'standard recogniser (prefer offline)',
          );
          settings.sttOnDevice = false;
          settings.sttPreferOffline = true;
          if (_ptt) {
            if (_pttHolding) {
              _sttActive = false;
              _listenAndroid();
            } else {
              _pttIdle();
            }
          } else {
            stopListening().then((_) => startListening());
          }
          onEngineFallback?.call(
            'Switched to Android\'s standard speech recogniser. For offline use, '
            'install your language in Google → Offline speech recognition.',
          );
        } else if (_ptt) {
          _pttIdle(); // one shot: no automatic restart in push-to-talk
        } else if (code == 9) {
          stopListening();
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
    if (_android && !_ptt) {
      if (_feeding) {
        _speech.feed(bytes);
      } else {
        _preroll.add(bytes);
        _prerollBytes += bytes.length;
        while (_prerollBytes > _prerollMax && _preroll.length > 1) {
          _prerollBytes -= _preroll.removeAt(0).length;
        }
      }
    }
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
          // Android 13+: keep our mic and stream what was said into the
          // recogniser, so the words that triggered barge-in aren't lost.
          _feedNext =
              _android && !_feedBroken && (_speech._feedSupported ?? false);
          onBargeIn?.call();
          interrupt();
        }
      }
    }

    while (!_vad!.isEmpty()) {
      final seg = _vad!.front();
      _vad!.pop();
      if (_feeding) {
        // You stopped talking: end the stream so the recogniser answers now.
        _endFed('end of speech');
        continue;
      }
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

  /// Nothing queued, being synthesised or playing.
  Future<bool> quiet() async =>
      !_replyOpen &&
      !_synthBusy &&
      _queue.isEmpty &&
      await player.pendingMs() <= 0;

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

  /// Diagnostic: run a 16 kHz mono PCM16 WAV through exactly the path
  /// barge-in uses (1.5 s pre-roll chunk, then live 40 ms chunks).
  Future<String> testFedRecognition(String wavPath) async {
    if (!await _speech.feedSupported()) {
      return 'feeding audio needs Android 13+';
    }
    final f = File(wavPath);
    if (!f.existsSync()) return 'no test file at $wavPath';
    final pcm = (await f.readAsBytes()).sublist(44);
    final done = Completer<String>();
    final sub = _speech.events.listen((e) {
      if (done.isCompleted) return;
      if (e['type'] == 'partial') log('fed test partial: "${e['text']}"');
      if (e['type'] == 'final') done.complete('heard: "${e['text']}"');
      if (e['type'] == 'error') {
        done.complete('error ${e['code']} (${_sttErrors[e['code']] ?? '?'})');
      }
    });
    try {
      await _speech.startFed(settings);
      const pre = 48000;
      await _speech.feed(
        Uint8List.fromList(pcm.sublist(0, math.min(pre, pcm.length))),
      );
      for (var o = pre; o < pcm.length && !done.isCompleted; o += 1280) {
        await _speech.feed(
          Uint8List.fromList(pcm.sublist(o, math.min(o + 1280, pcm.length))),
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      await _speech.endAudio();
      final r = await done.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => 'timeout: recogniser never answered',
      );
      log('Fed recognition test → $r');
      return r;
    } finally {
      await sub.cancel();
    }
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
