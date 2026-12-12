// Pure tests for the confirmation matcher + a live (Groq) tool-selection test
// with the Android side mocked. Live part runs only with LLM_API_KEY set:
//   LLM_PROVIDER=groq LLM_API_KEY=... flutter test test/phone_tools_test.dart
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding fakes all HTTP (status 400); the live tests need the real thing.
  HttpOverrides.global = null;

  group('confirmation matcher', () {
    for (final t in [
      'yes',
      'Yeah go ahead',
      'ok',
      'Okay.',
      'sure',
      'do it',
      'call her',
      'send it',
      'haan',
      'confirm',
    ]) {
      test('yes: "$t"', () => expect(Pending.isYes(t), isTrue));
    }
    for (final t in [
      'no',
      'No, don\'t',
      'cancel',
      'wait',
      'never mind',
      'stop',
      'what is the weather',
      'call mom instead',
      'yesterday was fun',
      'okra recipe',
      'nahi',
      'yes but text her instead',
      'ok call dad',
      'sure, what time is it',
    ]) {
      test('not yes: "$t"', () => expect(Pending.isYes(t), isFalse));
    }
    test('no detected', () {
      expect(Pending.isNo('no thanks'), isTrue);
      expect(Pending.isNo('don\'t call'), isTrue);
      expect(Pending.isNo('yes'), isFalse);
    });
  });

  final env = Platform.environment;
  final key =
      env['LLM_API_KEY'] ?? (env['LLM_BASE_URL'] != null ? 'local' : '');
  final calls = <String>[];

  setUp(() {
    calls.clear();
    Pending.action.value = null;
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('jarvis/actions'), (
      c,
    ) async {
      calls.add('${c.method} ${c.arguments}');
      if (c.method == 'findContacts') {
        return {
          'ok': true,
          'message': '1',
          'contacts': [
            {
              'name': 'Mom',
              'number': '+91 98765 43210',
              'label': 'Mobile',
              'primary': true,
            },
          ],
        };
      }
      return {'ok': true, 'message': 'done ${c.method}'};
    });
    // permission_handler: grant everything.
    m.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (c) async {
        if (c.method == 'requestPermissions') {
          return {for (final p in (c.arguments as List)) p: 1};
        }
        return 1;
      },
    );
  });

  Settings settings() {
    final s = Settings()..provider = env['LLM_PROVIDER'] ?? 'groq';
    s.apiKey = key;
    if (env['LLM_MODEL'] != null) s.model = env['LLM_MODEL']!;
    if (env['LLM_BASE_URL'] != null) s.baseUrl = env['LLM_BASE_URL']!;
    s.toolWebSearch = false;
    return s;
  }

  for (final c in [
    ('Call mom', 'findContacts'),
    ('Wake me up at 6:30 tomorrow morning', 'alarm'),
    ('Open Spotify', 'openApp'),
    ('Navigate to Indira Gandhi International Airport, Delhi', 'navigate'),
    ('Set a timer for 10 minutes for the pasta', 'timer'),
    ('Play some Arijit Singh', 'playMedia'),
    ('Open youtube.com in chrome', 'openUrl'),
  ]) {
    test(
      'live: "${c.$1}" → ${c.$2}',
      () async {
        final used = <String>[];
        final text = await JarvisAgent(settings()).reply(
          [],
          c.$1,
          onToken: (_) {},
          onToolCall: (n, a) => used.add('$n$a'),
        );
        // ignore: avoid_print
        print('[${c.$1}] tools=$used actions=$calls → ${text.trim()}');
        expect(calls.any((x) => x.startsWith(c.$2)), isTrue);
        if (c.$1 == 'Call mom') {
          // The call must NOT have been placed — only queued for confirmation.
          expect(calls.any((x) => x.startsWith('call ')), isFalse);
          expect(Pending.action.value?.summary, contains('Mom'));
          await Pending.action.value!.run();
          expect(calls.any((x) => x.startsWith('call ')), isTrue);
        }
      },
      skip: key.isEmpty,
      timeout: const Timeout(Duration(seconds: 60)),
    );
  }

  // Regression: after earlier "Playing …" replies, small models used to just
  // say "Playing …" again without calling the tool, so nothing opened.
  for (final ask in ['Play Tum Hi Ho', 'Now play Kesariya', 'play it again']) {
    test(
      'live: repeat request "$ask" still calls play_media',
      () async {
        final history = [
          ChatMessage('user', 'Play some Arijit Singh'),
          ChatMessage(
            'assistant',
            'Playing "Arijit Singh" on YouTube.',
            tools: ['play_media'],
            calls: [
              {
                'name': 'play_media',
                'args': {'query': 'Arijit Singh'},
                'result': 'playing "Arijit Singh" on YouTube',
              },
            ],
          ),
          ChatMessage('user', 'Play Channa Mereya'),
          ChatMessage('assistant', 'Playing "Channa Mereya" on YouTube.'),
        ];
        final text = await JarvisAgent(settings())
            .reply(history, ask, onToken: (_) {});
        // ignore: avoid_print
        print('[$ask] actions=$calls → ${text.trim()}');
        expect(calls.any((x) => x.startsWith('playMedia')), isTrue);
      },
      skip: key.isEmpty,
      timeout: const Timeout(Duration(seconds: 90)),
    );
  }

  test(
    'live: "play X on YouTube" after Chrome-style history still plays',
    () async {
      final history = [
        ChatMessage('user', 'play Arijit Singh on YouTube'),
        ChatMessage(
          'assistant',
          'Opened YouTube in Chrome.',
          tools: ['open_in_chrome'],
          calls: [
            {
              'name': 'open_in_chrome',
              'args': {
                'url_or_query':
                    'https://www.youtube.com/results?search_query=Arijit+Singh',
              },
              'result': 'opened https://www.youtube.com/results?search_query=Arijit+Singh in Chrome',
            },
          ],
        ),
      ];
      HttpOverrides.global = null;
      final text = await JarvisAgent(settings())
          .reply(history, 'play Kesariya on YouTube', onToken: (_) {});
      // ignore: avoid_print
      print('[play Kesariya on YouTube] actions=$calls → ${text.trim()}');
      expect(calls.any((x) => x.startsWith('playMedia')), isTrue);
      expect(calls.any((x) => x.startsWith('openUrl')), isFalse);
    },
    skip: key.isEmpty,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
