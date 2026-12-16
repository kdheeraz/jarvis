// Does the model pick the right free info tool by itself?
//   LLM_PROVIDER=ollama LLM_BASE_URL=http://localhost:11434 LLM_MODEL=gemma4:e2b \
//     flutter test test/info_live_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/info_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  final env = Platform.environment;
  final key =
      env['LLM_API_KEY'] ?? (env['LLM_BASE_URL'] != null ? 'local' : '');
  Settings settings() {
    final s = Settings()..provider = env['LLM_PROVIDER'] ?? 'ollama';
    s.apiKey = key;
    if (env['LLM_MODEL'] != null) s.model = env['LLM_MODEL']!;
    if (env['LLM_BASE_URL'] != null) s.baseUrl = env['LLM_BASE_URL']!;
    return s;
  }

  setUpAll(() async {
    HttpOverrides.global = null;
    await UserPlace.refresh(); // the app does this in the background
  });

  for (final (ask, want) in [
    ("What's the weather like today?", 'weather'),
    ('Will it rain in Mumbai tomorrow?', 'weather'),
    ('Who was Homi Bhabha?', 'wikipedia'),
    ("What's in the news today?", 'news'),
    ('Any news about ISRO?', 'news'),
  ]) {
    test(
      'live: "$ask" → $want',
      () async {
        final used = <String>[];
        final text = await JarvisAgent(settings()).reply(
          const [],
          ask,
          onToken: (_) {},
          onToolResult: (name, args, result) => used.add('$name$args'),
        );
        // ignore: avoid_print
        print('[$ask] tools=$used → ${text.trim().replaceAll('\n', ' ')}');
        expect(used.any((u) => u.startsWith(want)), isTrue);
      },
      skip: key.isEmpty,
      timeout: const Timeout(Duration(seconds: 120)),
    );
  }
}
