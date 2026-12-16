import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'log.dart';

/// sherpa-onnx needs real file paths, so bundled models are copied out of the
/// APK into app storage on first launch (and again when [_version] changes).
class ModelFiles {
  static const _version = 'jarvis-medium+moonshine-tiny+silero+kws-2';
  static const _prefix = 'assets/models/';

  static late String root;

  static String get vad => '$root/vad/silero_vad.onnx';
  static String get sttDir => '$root/stt';
  static String get ttsDir => '$root/tts';
  static String get kwsDir => '$root/kws';

  static Future<void> ensure({void Function(String)? onProgress}) async {
    final base = await getApplicationSupportDirectory();
    root = '${base.path}/models';
    final marker = File('$root/.version');
    if (marker.existsSync() && marker.readAsStringSync() == _version) return;

    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    final assets = manifest
        .listAssets()
        .where((a) => a.startsWith(_prefix))
        .toList();
    log('Copying ${assets.length} model files to storage…');
    var i = 0;
    for (final a in assets) {
      i++;
      onProgress?.call('Unpacking models ($i/${assets.length})');
      final out = File('$root/${a.substring(_prefix.length)}');
      await out.parent.create(recursive: true);
      final data = await rootBundle.load(a);
      await out.writeAsBytes(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        flush: true,
      );
    }
    marker.writeAsStringSync(_version);
    log('Models ready');
  }

  /// Force a re-copy on next launch (admin action).
  static Future<void> invalidate() async {
    final m = File('$root/.version');
    if (m.existsSync()) await m.delete();
  }
}
