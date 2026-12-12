import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'log.dart';

/// Gemma 4 builds for LiteRT-LM (Apache-2.0, not gated on Hugging Face).
class LocalModel {
  const LocalModel(this.id, this.label, this.file, this.sizeGb, this.minRamGb);
  final String id, label, file;
  final double sizeGb;
  final int minRamGb;

  String get hfUrl =>
      'https://huggingface.co/litert-community/$id-litert-lm/resolve/main/$file?download=true';
}

const localModels = <LocalModel>[
  LocalModel(
    'gemma-4-E4B-it',
    'Gemma 4 E4B — best tools (3.7 GB)',
    'gemma-4-E4B-it.litertlm',
    3.66,
    8,
  ),
  LocalModel(
    'gemma-4-E2B-it',
    'Gemma 4 E2B — faster (2.6 GB)',
    'gemma-4-E2B-it.litertlm',
    2.59,
    6,
  ),
];

LocalModel localModelById(String id) =>
    localModels.firstWhere((m) => m.id == id, orElse: () => localModels.first);

/// One turn's step result, shaped like the cloud streamers' result.
typedef LocalStep = ({
  String content,
  List<({String name, Map<String, dynamic> args})> calls,
});

/// Bridge to LocalLlm.kt (Google LiteRT-LM). Everything runs on the phone.
class LocalLlm {
  static const _ch = MethodChannel('jarvis/llm');
  static const _ev = EventChannel('jarvis/llm/events');
  static Stream<Map>? _events;
  static Stream<Map> get events => _events ??= _ev
      .receiveBroadcastStream()
      .map((e) => e as Map)
      .asBroadcastStream();

  /// Download progress (0..1), or null when idle. Shown in the admin screen.
  static final download = ValueNotifier<double?>(null);
  static final status = ValueNotifier<String>('Not loaded');
  static http.Client? _dl;
  static Future<bool>? _loading;
  static String? _loadedPath;

  static Future<String> dir() async =>
      '${(await getApplicationSupportDirectory()).path}/llm';

  static Future<File> fileFor(LocalModel m) async =>
      File('${await dir()}/${m.file}');

  static Future<bool> isDownloaded(LocalModel m) async =>
      (await fileFor(m)).exists();

  /// Resumable download from [url] (Hugging Face, or your Mac over Wi-Fi).
  static Future<void> fetch(LocalModel m, String url) async {
    if (download.value != null) return;
    final out = await fileFor(m);
    await out.parent.create(recursive: true);
    final part = File('${out.path}.part');
    download.value = 0;
    _dl = http.Client();
    try {
      for (var attempt = 0; attempt < 5; attempt++) {
        final have = part.existsSync() ? part.lengthSync() : 0;
        final req = http.Request('GET', Uri.parse(url));
        if (have > 0) req.headers['Range'] = 'bytes=$have-';
        try {
          final res = await _dl!.send(req);
          if (res.statusCode == 416) break; // already complete
          if (res.statusCode != 200 && res.statusCode != 206) {
            throw HttpException('HTTP ${res.statusCode}');
          }
          final resumed = res.statusCode == 206;
          final total = (res.contentLength ?? 0) + (resumed ? have : 0);
          final sink = part.openWrite(
            mode: resumed ? FileMode.append : FileMode.write,
          );
          var got = resumed ? have : 0;
          var lastTick = 0;
          await for (final chunk in res.stream) {
            sink.add(chunk);
            got += chunk.length;
            if (total > 0 && got - lastTick > 4 << 20) {
              lastTick = got;
              download.value = got / total;
            }
          }
          await sink.close();
          if (total > 0 && got < total) {
            throw const HttpException('connection dropped');
          }
          break;
        } on http.ClientException {
          if (download.value == null) return; // cancelled
          rethrow;
        } catch (e) {
          log('Model download attempt ${attempt + 1} failed: $e');
          if (attempt == 4) rethrow;
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }
      await part.rename(out.path);
      log(
        'Model downloaded: ${out.path} (${(out.lengthSync() / 1e9).toStringAsFixed(2)} GB)',
      );
    } finally {
      _dl?.close();
      _dl = null;
      download.value = null;
    }
  }

  static void cancelFetch() {
    download.value = null;
    _dl?.close();
  }

  static Future<void> delete(LocalModel m) async {
    final f = await fileFor(m);
    if (_loadedPath == f.path) await unload();
    for (final p in [f, File('${f.path}.part')]) {
      if (p.existsSync()) await p.delete();
    }
  }

  /// Loads the model into memory (5–20 s the first time). Safe to call often.
  static Future<bool> ensureLoaded(
    LocalModel m, {
    String backend = 'gpu',
    int maxTokens = 4096,
  }) async {
    final path = (await fileFor(m)).path;
    if (_loadedPath == path) return true;
    if (_loading != null) return _loading!;
    final c = Completer<bool>();
    _loading = c.future;
    try {
      if (!File(path).existsSync()) {
        status.value = 'Model not downloaded';
        c.complete(false);
        return false;
      }
      status.value = 'Loading ${m.id}…';
      final r = Map<String, dynamic>.from(
        await _ch.invokeMethod('load', {
          'path': path,
          'backend': backend,
          'maxTokens': maxTokens,
        }) as Map,
      );
      if (r['ok'] == true) {
        _loadedPath = path;
        status.value =
            'Loaded ${m.id} on ${(r['backend'] as String).toUpperCase()} in '
            '${((r['ms'] as num) / 1000).toStringAsFixed(1)} s';
        if (r['fellBack'] == true) {
          log('LLM GPU init failed, using CPU: ${r['gpuError']}');
        }
        log(status.value);
        c.complete(true);
      } else {
        status.value = 'Load failed: ${r['error']}';
        log(status.value);
        c.complete(false);
      }
    } catch (e) {
      status.value = 'Load failed: $e';
      c.complete(false);
    } finally {
      _loading = null;
    }
    return c.future;
  }

  static Future<void> unload() async {
    _loadedPath = null;
    status.value = 'Not loaded';
    await _ch.invokeMethod('unload');
  }

  // ----------------------------------------------------------------- turns

  static int _seq = 0;
  final String id = 'turn${++_seq}';
  bool _started = false;

  /// First call starts the conversation; later calls send tool results.
  Future<LocalStep> step({
    required String system,
    required List<Map<String, dynamic>> history,
    required String user,
    required List<Map<String, dynamic>> toolSchemas,
    required double temperature,
    required List<({String name, String result})> toolResults,
    required void Function(String) onToken,
  }) async {
    final done = Completer<LocalStep>();
    final text = StringBuffer();
    final sub = events.where((e) => e['id'] == id).listen((e) {
      switch (e['type']) {
        case 'token':
          final t = e['text'] as String;
          text.write(t);
          onToken(t);
        case 'done':
          final calls = [
            for (final c in (e['toolCalls'] as List? ?? const []))
              (
                name: (c as Map)['name'] as String,
                args: Map<String, dynamic>.from(
                  jsonDecode(c['args'] as String) as Map,
                ),
              ),
          ];
          if (!done.isCompleted) {
            done.complete((content: text.toString(), calls: calls));
          }
        case 'error':
          if (!done.isCompleted) {
            done.completeError(Exception('On-device LLM: ${e['text']}'));
          }
      }
    });
    try {
      if (!_started) {
        _started = true;
        await _ch.invokeMethod('start', {
          'id': id,
          'system': system,
          'history': history,
          'user': user,
          'tools': [for (final s in toolSchemas) jsonEncode(s)],
          'temperature': temperature,
        });
      } else {
        await _ch.invokeMethod('toolResults', {
          'id': id,
          'results': [
            for (final r in toolResults) {'name': r.name, 'result': r.result},
          ],
        });
      }
      return await done.future;
    } finally {
      await sub.cancel();
    }
  }

  Future<void> cancel() => _ch.invokeMethod('cancel', {'id': id});
  Future<void> end() => _ch.invokeMethod('end', {'id': id});
}

/// Native init error from MainActivity (null when the LLM bridge is fine).
Future<String?> localLlmBootError() async {
  try {
    return await const MethodChannel('jarvis/llm/boot')
        .invokeMethod<String>('get');
  } catch (_) {
    return null;
  }
}
