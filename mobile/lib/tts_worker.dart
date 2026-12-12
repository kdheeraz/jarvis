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

  Future<void> start(TtsParams p) async {
    final ready = Completer<void>();
    _rx.listen((msg) {
      if (msg is SendPort) {
        _send = msg;
      } else if (msg is Map && msg['ready'] == true) {
        sampleRate = msg['sampleRate'] as int;
        if (!ready.isCompleted) ready.complete();
      } else if (msg is Map && msg['error'] != null) {
        final c = _pending.remove(msg['id']);
        final e = Exception(msg['error']);
        if (c != null) {
          c.completeError(e);
        } else if (!ready.isCompleted) {
          ready.completeError(e);
        }
      } else if (msg is Map && msg['id'] != null) {
        final data = (msg['samples'] as TransferableTypedData).materialize();
        _pending.remove(msg['id'])?.complete(data.asFloat32List());
      }
    });
    _iso = await Isolate.spawn(_main, [_rx.sendPort, p]);
    await ready.future;
    log('TTS ready (${sampleRate}Hz)');
  }

  Future<Float32List> synth(String text) {
    final id = _nextId++;
    final c = Completer<Float32List>();
    _pending[id] = c;
    _send!.send({'id': id, 'text': text});
    return c.future;
  }

  Future<void> reconfigure(TtsParams p) async {
    stop();
    await start(p);
  }

  void stop() {
    _iso?.kill(priority: Isolate.immediate);
    _iso = null;
    for (final c in _pending.values) {
      c.completeError(StateError('tts stopped'));
    }
    _pending.clear();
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
