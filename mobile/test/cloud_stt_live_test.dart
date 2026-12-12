// Live Groq Whisper check through the app's own WAV encoder + client.
//   GROQ_KEY=... STT_WAV=/path/16k-mono.wav flutter test test/cloud_stt_live_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/cloud_stt.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  final key = Platform.environment['GROQ_KEY'] ?? '';
  final wav = Platform.environment['STT_WAV'] ?? '';
  test('groq whisper transcribes', () async {
    final bytes = File(wav).readAsBytesSync();
    final bd = ByteData.sublistView(bytes);
    final n = (bytes.length - 44) ~/ 2;
    final samples = Float32List(n);
    for (var i = 0; i < n; i++) {
      samples[i] = bd.getInt16(44 + i * 2, Endian.little) / 32768.0;
    }
    final s = Settings()..keys['groq'] = key;
    final text = await transcribeGroq(samples, s);
    // ignore: avoid_print
    print('TRANSCRIPT: $text');
    expect(text.toLowerCase(), contains('systems are online'));
  }, skip: key.isEmpty || wav.isEmpty);
}
