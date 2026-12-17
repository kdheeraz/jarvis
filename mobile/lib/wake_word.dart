import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:record/record.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'log.dart';
import 'model_files.dart';
import 'voice.dart';

/// "Hey Jarvis" — offline wake word (sherpa-onnx keyword spotter, ~5 MB).
///
/// Listens only while Jarvis itself isn't using the mic (voice off, or
/// paused because the app is in the background). A foreground service
/// (WakeService.kt) keeps the mic usable in the background, with a
/// permanent notification, as Android 14 requires.
class WakeWord {
  WakeWord(this.voice);
  final VoiceEngine voice;

  static WakeWord? current;
  static const _ch = MethodChannel('jarvis/wake');

  /// Called on detection. [foreground] is false when the app is in the
  /// background (the native side then brings Jarvis to the front).
  void Function()? onWake;

  so.KeywordSpotter? _kws;
  so.OnlineStream? _stream;
  double _builtThreshold = -1;
  final _rec = AudioRecorder();
  StreamSubscription<Uint8List>? _sub;
  bool _running = false;
  bool _serviceOn = false;
  bool _foreground = true;
  DateTime _lastFire = DateTime(2000);
  Future<void> _queue = Future.value();

  bool get enabled => voice.settings.wakeWord;
  bool get running => _running;

  /// Sensitivity 0..1 → detection threshold (lower = triggers more easily).
  double get _threshold => 0.35 - 0.25 * voice.settings.wakeSensitivity;

  bool get _want =>
      enabled &&
      voice.ready &&
      (voice.state.value == VoiceState.off || voice.suspended);

  void attach() {
    current = this;
    voice.state.addListener(sync);
    voice.beforeMic = () => _serial(_stop);
    sync();
  }

  /// App moved to/from the foreground.
  void setForeground(bool fg) {
    _foreground = fg;
    sync();
  }

  /// Start or stop listening to match the current state. Safe to call often.
  void sync() => _serial(() async {
    await _service(enabled);
    if (_want && !_running) {
      await _start();
    } else if (!_want && _running) {
      await _stop();
    } else if (_running && _threshold != _builtThreshold) {
      await _stop();
      await _start();
    }
  });

  Future<void> _serial(Future<void> Function() f) =>
      _queue = _queue.then((_) => f()).catchError((Object e) {
        log('Wake word: $e');
      });

  Future<void> _service(bool on) async {
    if (on == _serviceOn) return;
    try {
      await _ch.invokeMethod(on ? 'startService' : 'stopService');
      _serviceOn = on;
    } catch (e) {
      log('Wake word service: $e');
    }
  }

  void _build() {
    final t = _threshold;
    if (_kws != null && t == _builtThreshold) return;
    _stream?.free();
    _kws?.free();
    final d = ModelFiles.kwsDir;
    _kws = so.KeywordSpotter(
      so.KeywordSpotterConfig(
        model: so.OnlineModelConfig(
          transducer: so.OnlineTransducerModelConfig(
            encoder: '$d/encoder.int8.onnx',
            decoder: '$d/decoder.int8.onnx',
            joiner: '$d/joiner.int8.onnx',
          ),
          tokens: '$d/tokens.txt',
          numThreads: 1,
          debug: false,
        ),
        keywordsFile: '$d/keywords.txt',
        keywordsThreshold: t,
        // Boosting the phrase made it catch Indian-English "Hey Jarvis"
        // in tests with no extra false triggers.
        keywordsScore: 2.0,
      ),
    );
    _stream = _kws!.createStream();
    _builtThreshold = t;
  }

  Future<void> _start() async {
    if (!await _rec.hasPermission()) return;
    _build();
    final pcm = await _rec.startStream(
      const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        // Plain recording mode: never puts the phone in call mode (which
        // would change media volume / routing) while idle.
        androidConfig: AndroidRecordConfig(
          audioSource: AndroidAudioSource.voiceRecognition,
          audioManagerMode: AudioManagerMode.modeNormal,
        ),
      ),
    );
    _sub = pcm.listen(_onPcm);
    _running = true;
    log('Wake word listening ("Hey Jarvis")');
  }

  Future<void> _stop() async {
    if (!_running) return;
    _running = false;
    await _sub?.cancel();
    _sub = null;
    await _rec.stop();
    if (_kws != null && _stream != null) _kws!.reset(_stream!);
    log('Wake word paused');
  }

  void _onPcm(Uint8List bytes) {
    final kws = _kws, st = _stream;
    if (!_running || kws == null || st == null) return;
    final bd = ByteData.sublistView(bytes);
    final f = Float32List(bytes.length ~/ 2);
    for (var i = 0; i < f.length; i++) {
      f[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
    }
    st.acceptWaveform(samples: f, sampleRate: 16000);
    while (kws.isReady(st)) {
      kws.decode(st);
      final k = kws.getResult(st).keyword;
      if (k.isNotEmpty) {
        kws.reset(st);
        _fire(k);
        return;
      }
    }
  }

  void _fire(String keyword) {
    final now = DateTime.now();
    if (now.difference(_lastFire) < const Duration(seconds: 2)) return;
    _lastFire = now;
    log('Wake word: "${keyword.replaceAll('_', ' ').toLowerCase()}"');
    _serial(() async {
      await _stop(); // free the mic for the recogniser
      voice.interrupt(); // Jarvis may be speaking first: let the user in
      await voice.chime();
      if (_foreground) {
        onWake?.call();
      } else {
        // Bring Jarvis to the front as the assistant; that launch starts
        // listening (or posts a "tap to talk" notification if Android
        // won't let us open from the background).
        await _ch.invokeMethod('wake');
      }
    });
  }

  /// Can Jarvis open itself from the background? ("Display over other apps")
  static Future<bool> canOpenFromBackground() async =>
      (await _ch.invokeMethod<bool>('canOverlay')) ?? false;

  static Future<void> requestOpenFromBackground() =>
      _ch.invokeMethod('requestOverlay');
}
