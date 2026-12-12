import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as so;

import 'log.dart';

class TtsParams {
  TtsParams(
    this.dir,
    this.lengthScale,
    this.noiseScale,
    this.noiseW,
    this.threads,
  );
  final String dir;
  final double lengthScale, noiseScale, noiseW;
  final int threads;
}

/// Piper (VITS) synthesis on a background isolate so the UI and the mic/VAD
/// loop never stall. The FFI handle must be created inside the isolate.
class TtsWorker {
  Isolate? _iso;
  SendPort? _send;
  final _rx = ReceivePort();
  final _pending = <int, Completer<Float32List>>{};
  int _nextId = 0;
  int sampleRate = 22050;
  TtsParams? _params;
  final _exit = ReceivePort();

  bool _listening = false;
  Completer<void>? _readyWaiter;

  Future<void> start(TtsParams p) async {
    _params = p;
    if (!_listening) {
      // Ports are single-subscription: listen once, reuse across restarts.
      _listening = true;
      _rx.listen(_onMessage);
      // If the synthesis isolate dies, fail what it owed (so Jarvis never
      // waits forever) and bring it back up.
      _exit.listen((_) {
        if (_iso == null) return; // deliberate stop()
        log('TTS worker died — restarting');
        _iso = null;
        _send = null;
        _failPending('tts worker died');
        final params = _params;
        if (params != null) unawaited(start(params).catchError((_) {}));
      });
    }
    final ready = _readyWaiter = Completer<void>();
    _iso = await Isolate.spawn(_main, [
      _rx.sendPort,
      p,
    ], onExit: _exit.sendPort);
    await ready.future;
    log('TTS ready (${sampleRate}Hz)');
  }

  void _onMessage(dynamic msg) {
    final ready = _readyWaiter;
    if (msg is SendPort) {
      _send = msg;
    } else if (msg is Map && msg['ready'] == true) {
      sampleRate = msg['sampleRate'] as int;
      if (ready != null && !ready.isCompleted) ready.complete();
    } else if (msg is Map && msg['error'] != null) {
      final c = _pending.remove(msg['id']);
      final e = Exception(msg['error']);
      if (c != null) {
        c.completeError(e);
      } else if (ready != null && !ready.isCompleted) {
        ready.completeError(e);
      }
    } else if (msg is Map && msg['id'] != null) {
      final data = (msg['samples'] as TransferableTypedData).materialize();
      _pending.remove(msg['id'])?.complete(data.asFloat32List());
    }
  }

  void _failPending(String why) {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError(why));
    }
    _pending.clear();
  }

  /// Never hangs: fails after [timeout] so the reply can carry on.
  Future<Float32List> synth(
    String text, {
    Duration timeout = const Duration(seconds: 20),
  }) {
    final send = _send;
    if (send == null) return Future.error(StateError('tts not ready'));
    final id = _nextId++;
    final c = Completer<Float32List>();
    _pending[id] = c;
    send.send({'id': id, 'text': text});
    return c.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw TimeoutException('TTS took over ${timeout.inSeconds}s');
      },
    );
  }

  Future<void> reconfigure(TtsParams p) async {
    stop();
    await start(p);
  }

  void stop() {
    final iso = _iso;
    _iso = null; // marks the exit as deliberate
    _send = null;
    iso?.kill(priority: Isolate.immediate);
    _failPending('tts stopped');
  }

  static void _main(List args) {
    final out = args[0] as SendPort;
    final p = args[1] as TtsParams;
    final inbox = ReceivePort();
    out.send(inbox.sendPort);
    so.OfflineTts tts;
    try {
      so.initBindings();
      tts = so.OfflineTts(
        so.OfflineTtsConfig(
          model: so.OfflineTtsModelConfig(
            vits: so.OfflineTtsVitsModelConfig(
              model: '${p.dir}/jarvis-medium.onnx',
              tokens: '${p.dir}/tokens.txt',
              dataDir: '${p.dir}/espeak-ng-data',
              lengthScale: p.lengthScale,
              noiseScale: p.noiseScale,
              noiseScaleW: p.noiseW,
            ),
            numThreads: p.threads,
            debug: false,
          ),
        ),
      );
    } catch (e) {
      out.send({'error': 'TTS init failed: $e', 'id': null});
      return;
    }
    out.send({'ready': true, 'sampleRate': tts.sampleRate});
    inbox.listen((msg) {
      final m = msg as Map;
      try {
        final a = tts.generate(text: m['text'] as String);
        out.send({
          'id': m['id'],
          'samples': TransferableTypedData.fromList([a.samples]),
        });
      } catch (e) {
        out.send({'id': m['id'], 'error': '$e'});
      }
    });
  }
}
