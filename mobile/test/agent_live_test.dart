// Live round-trip against a real provider. Skipped unless LLM_API_KEY is set:
//   LLM_PROVIDER=groq LLM_API_KEY=... [LLM_MODEL=...] flutter test test/agent_live_test.dart
// LLM_PROVIDER: ollama | groq | gemini | sarvam | xai | custom (default ollama)
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  final env = Platform.environment;
  final key =
      env['LLM_API_KEY'] ?? (env['LLM_BASE_URL'] != null ? 'local' : '');
  final s = Settings()..provider = env['LLM_PROVIDER'] ?? 'ollama';
  s.apiKey = key;
  if (env['LLM_MODEL'] != null) s.model = env['LLM_MODEL']!;
  if (env['LLM_BASE_URL'] != null) s.baseUrl = env['LLM_BASE_URL']!;

  test('lists models', () async {
    final models = await JarvisAgent(s).listModels();
    expect(models, isNotEmpty);
    // ignore: avoid_print
    print('model ${s.model} available: ${models.contains(s.model)}');
  }, skip: key.isEmpty);

  for (final c in [
    ('calculator', 'What is 37 times 41? Use the calculator.'),
    ('datetime_tool', 'What day of the week is it today?'),
    (
      'web_search',
      'Search the web: who won the most recent F1 world championship?',
    ),
  ]) {
    test(
      'tool call: ${c.$1}',
      () async {
        final used = <String>[];
        final sw = Stopwatch()..start();
        final text = await JarvisAgent(
          s,
        ).reply([], c.$2, onToken: (_) {}, onToolCall: (n, _) => used.add(n));
        // ignore: avoid_print
        print('[${c.$1}] ${sw.elapsedMilliseconds}ms tools=$used → $text');
        expect(used, contains(c.$1));
        expect(text.trim(), isNotEmpty);
      },
      skip: key.isEmpty,
      timeout: const Timeout(Duration(seconds: 90)),
    );
  }
}
