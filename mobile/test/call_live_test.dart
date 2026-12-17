// Live: does the model really use call_contact, whatever the chat looks like?
//   LLM_PROVIDER=ollama LLM_BASE_URL=http://localhost:11434 LLM_MODEL=gemma4:e4b \
//   flutter test test/call_live_test.dart
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  test('the record shows which replies really did something', () {
    final t = JarvisAgent.transcript([
      ChatMessage('user', 'call Rahul'),
      ChatMessage('assistant', 'Calling Rahul.'),
      ChatMessage(
        'assistant',
        'Call Amit?',
        calls: [
          {
            'name': 'call_contact',
            'args': {'who': 'Amit'},
          },
        ],
      ),
    ]);
    expect(t, contains('Jarvis [words only, no tool used]: Calling Rahul.'));
    expect(t, contains('Jarvis [used call_contact, Amit]: Call Amit?'));
    expect(JarvisAgent.transcript([]), '');
  });

  test('the engine\'s malformed tool call errors are recognised', () {
    for (final e in [
      'On-device LLM: Failed to parse tool calls from code block: call:x',
      'Failed to match tool_call_regex in code block: x',
    ]) {
      expect(JarvisAgent.isBadToolCall(Exception(e)), isTrue);
    }
    expect(JarvisAgent.isBadToolCall(Exception('model not loaded')), isFalse);
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final env = Platform.environment;
  final url = env['LLM_BASE_URL'] ?? '';

  ChatMessage u(String t) => ChatMessage('user', t);
  ChatMessage a(String t) => ChatMessage('assistant', t);
  ChatMessage asked(String who) => ChatMessage(
    'assistant',
    'Call $who (Mobile, 9000000003)?',
    tools: ['call_contact'],
    calls: [
      {
        'name': 'call_contact',
        'args': {'who': who},
        'result':
            'CONFIRMATION REQUIRED. Ask the user exactly one short '
            'question: "Call $who (Mobile, 9000000003)?" and stop. Do NOT '
            'call this tool again — the app executes it itself when the user '
            'says yes.',
      },
    ],
  );
  final chats = <String, List<ChatMessage>>{
    'empty': [],
    'one earlier call': [
      u('call Rahul'),
      asked('Rahul'),
      u('Yes'),
      a('Calling.'),
    ],
    'three earlier calls': [
      for (final n in ['Rahul', 'Amit', 'Rahul']) ...[
        u('call $n'), asked(n), u('Yes'), a('Calling.'), //
      ],
    ],
    'earlier false claims': [
      u('call Rahul'),
      a('Calling Rahul.'),
      u('call Amit'),
      a('Calling Amit.'),
    ],
    'many false claims': [
      for (var i = 0; i < 5; i++) ...[u('call Rahul'), a('Calling Rahul.')],
    ],
  };
  for (final proactive in [false, true]) {
    for (final e in chats.entries) {
      test(
        'speak first $proactive, ${e.key}',
        () async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(
              const MethodChannel('flutter.baseflow.com/permissions/methods'),
              (_) async => 1,
            )
            ..setMockMethodCallHandler(
              const MethodChannel('jarvis/actions'),
              (_) async => {
                'ok': true,
                'contacts': [
                  {'id': '1', 'name': 'Rahul', 'number': '9000000003'},
                  {'id': '2', 'name': 'Amit', 'number': '9000000004'},
                ],
              },
            );
          var ok = 0;
          for (final q in ['call Rahul', 'Call Amit', 'call Rahul please']) {
            Pending.action.value = null;
            final s = Settings()
              ..provider = env['LLM_PROVIDER'] ?? 'ollama'
              ..baseUrl = url
              ..model = env['LLM_MODEL'] ?? 'gemma4:e4b'
              ..proactive = proactive
              ..toolInfo = env['INFO'] != null;
            final used = <String>[];
            final t = await JarvisAgent(s).reply(
              e.value,
              q,
              onToken: (_) {},
              onToolCall: (n, x) => used.add('$n$x'),
            );
            if (Pending.action.value != null) ok++;
            // ignore: avoid_print
            print('RESULT [${e.key}|$proactive] $q → $used "${t.trim()}"');
          }
          expect(ok, 3);
        },
        skip: url.isEmpty,
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  }

  for (final (ask, tool) in [
    ('play it again', 'play_media'),
    ('tell him 8pm', 'reply_message'),
    ('call him', 'call_contact'),
    ('thanks', ''),
  ]) {
    test(
      'follow-up "$ask"',
      () async {
        final s = Settings()
          ..provider = env['LLM_PROVIDER'] ?? 'ollama'
          ..baseUrl = url
          ..model = env['LLM_MODEL'] ?? 'gemma4:e4b'
          ..proactive = true
          ..proactiveCloud = true;
        var ok = 0;
        for (var i = 0; i < 3; i++) {
          final used = <String>[];
          final t = await JarvisAgent(s).reply(
            [
              u('Play Channa Mereya'),
              ChatMessage(
                'assistant',
                'Playing "Channa Mereya" on YouTube.',
                calls: [
                  {
                    'name': 'play_media',
                    'args': {'query': 'Channa Mereya'},
                  },
                ],
              ),
              if (ask != 'play it again')
                a(
                  'Sir, Rahul on WhatsApp asks if you are still on for tonight.',
                ),
            ],
            ask,
            onToken: (_) {},
            onToolCall: (n, x) => used.add('$n$x'),
          );
          // ignore: avoid_print
          print('RESULT [$ask] → $used "${t.trim()}"');
          if (tool.isEmpty
              ? used.isEmpty
              : used.any((x) => x.startsWith(tool))) {
            ok++;
          }
        }
        expect(ok, 3);
      },
      skip: url.isEmpty,
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
}
