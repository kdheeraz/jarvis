import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'log.dart';
import 'settings.dart';

/// Whisper large-v3-turbo on Groq's OpenAI-compatible transcription endpoint.
/// Much more accurate than any Whisper that fits on a phone, ~0.3 s per
/// utterance. Uses the Groq key from the LLM provider settings.
Future<String> transcribeGroq(Float32List samples, Settings s) async {
  final key = s.keys['groq'] ?? '';
  if (key.isEmpty) {
    throw Exception(
      'Groq Whisper needs a Groq API key (Admin → provider Groq)',
    );
  }
  final sw = Stopwatch()..start();
  final req =
      http.MultipartRequest(
          'POST',
          Uri.parse('https://api.groq.com/openai/v1/audio/transcriptions'),
        )
        ..headers['Authorization'] = 'Bearer $key'
        ..fields['model'] = s.groqSttModel
        ..fields['response_format'] = 'json'
        ..fields['temperature'] = '0'
        ..files.add(
          http.MultipartFile.fromBytes(
            'file',
            _wav16k(samples),
            filename: 'speech.wav',
          ),
        );
  final lang = s.sttLanguage.split(RegExp('[-_]')).first.toLowerCase();
  if (lang.length == 2) req.fields['language'] = lang;
  if (s.sttPrompt.trim().isNotEmpty) req.fields['prompt'] = s.sttPrompt.trim();

  final resp = await http.Response.fromStream(
    await req.send().timeout(const Duration(seconds: 20)),
  );
  if (resp.statusCode != 200) {
    throw Exception(
      'Groq STT HTTP ${resp.statusCode}: '
      '${resp.body.length > 200 ? resp.body.substring(0, 200) : resp.body}',
    );
  }
  final text = (jsonDecode(resp.body)['text'] as String? ?? '').trim();
  log(
    'STT (groq ${s.groqSttModel}) ${(samples.length / 16000).toStringAsFixed(1)}s audio → ${sw.elapsedMilliseconds}ms: "$text"',
  );
  return _dropHallucination(text);
}

/// Whisper invents these on silence / noise.
String _dropHallucination(String t) {
  final n = t.toLowerCase().replaceAll(RegExp(r'[^a-z ]'), '').trim();
  const junk = {
    'thank you',
    'thanks for watching',
    'thank you for watching',
    'you',
    'bye',
    'subtitles by the amaraorg community',
    '',
  };
  return junk.contains(n) ? '' : t;
}

/// 16 kHz mono float samples → 16-bit PCM WAV bytes.
Uint8List _wav16k(Float32List samples) {
  const rate = 16000;
  final data = ByteData(44 + samples.length * 2);
  void str(int o, String s) {
    for (var i = 0; i < s.length; i++) {
      data.setUint8(o + i, s.codeUnitAt(i));
    }
  }

  str(0, 'RIFF');
  data.setUint32(4, 36 + samples.length * 2, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little); // PCM
  data.setUint16(22, 1, Endian.little); // mono
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  str(36, 'data');
  data.setUint32(40, samples.length * 2, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    data.setInt16(
      44 + i * 2,
      (samples[i].clamp(-1.0, 1.0) * 32767).round(),
      Endian.little,
    );
  }
  return data.buffer.asUint8List();
}
