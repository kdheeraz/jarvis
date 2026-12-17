// Speaking first: filtering, timing, judging, replies and privacy.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/proactive.dart';
import 'package:jarvis_mobile/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Proactive p;
  late List<String> spoken, prompts, native;
  late Map<String, dynamic> status;
  late List<Map> calendar;
  var answer = '';
  var t = DateTime(2026, 12, 16, 15);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    spoken = [];
    prompts = [];
    native = [];
    status = {};
    calendar = [];
    t = DateTime(2026, 12, 16, 15);
    answer = '{"decision":"speak","say":"Sir, Rahul asks about tonight."}';
    Pending.action.value = null;
    m.setMockMethodCallHandler(const MethodChannel('jarvis/notify'), (c) async {
      if (c.method == 'reply') native.add('${c.arguments}');
      return switch (c.method) {
        'status' => status,
        'events' => calendar,
        'hasAccess' => true,
        _ => null,
      };
    });
    final store = SettingsStore()..s.proactive = true;
    store.s.toolInfo = false; // no network
    p = Proactive.bare(store)
      ..now = (() => t)
      ..speak = ((x) async => spoken.add(x))
      ..think = (sys, user) async {
        prompts.add('$sys\n$user');
        return answer;
      };
    Proactive.current = p;
  });

  Incoming msg(String text, {String from = 'Rahul', bool group = false}) =>
      Incoming(
        key: 'k-$from',
        app: 'WhatsApp',
        sender: from,
        text: text,
        time: t,
        group: group,
        chat: group ? 'Family' : from,
        canReply: true,
      );

  Future<String> tool(String name, [Map<String, dynamic> a = const {}]) =>
      proactiveTools(p.s).firstWhere((x) => x.name == name).run(a);

  test('one-time codes are recognised, ordinary numbers are not', () {
    for (final x in [
      '123456 is your OTP for login',
      'Your verification code: 482-913',
      'Your WhatsApp code is 482913',
      'Use password 99887 to sign in',
    ]) {
      expect(isSecretText(x), isTrue, reason: x);
    }
    for (final x in [
      'See you at 8 tonight?',
      'The rent is 15000 this month',
      'Did you verify the booking?',
      'Call me on 9876543210',
    ]) {
      expect(isSecretText(x), isFalse, reason: x);
    }
  });

  test('SMS apps are never offered', () {
    expect(messageApps.keys.where((k) => k.contains('messaging')), isEmpty);
    expect(Settings().proactiveApps.every(messageApps.containsKey), isTrue);
  });

  test('quiet hours wrap past midnight', () {
    expect(inQuietHours(23, 22, 7), isTrue);
    expect(inQuietHours(3, 22, 7), isTrue);
    expect(inQuietHours(7, 22, 7), isFalse);
    expect(inQuietHours(14, 13, 15), isTrue);
    expect(inQuietHours(3, 0, 0), isFalse);
  });

  test('unclear verdicts mean hold', () {
    expect(parseVerdict('sure!').verdict, Verdict.hold);
    expect(parseVerdict('{"decision":"speak"}').verdict, Verdict.hold);
    expect(
      parseVerdict('```json\n{"decision":"speak","say":"Hi"}\n```').say,
      'Hi',
    );
  });

  test(
    'speaks an important message once; a code never reaches the model',
    () async {
      p.add(msg('123456 is your OTP', from: 'Bank'));
      p.add(msg('Still on for tonight?'));
      await p.tick();
      await p.tick();
      expect(spoken, ['Sir, Rahul asks about tonight.']);
      expect(prompts.single, isNot(contains('123456')));
      expect(p.unseen, isEmpty);
    },
  );

  test('held messages wait for "what did I miss?"', () async {
    answer = '{"decision":"hold"}';
    p.add(msg('lol'));
    await p.tick();
    expect(spoken, isEmpty);
    expect(await tool('missed_messages'), contains('"lol"'));
    expect(await tool('missed_messages'), contains('No unread'));
  });

  test('quiet hours: not judged, kept for later', () async {
    t = DateTime(2026, 12, 16, 23);
    p.add(msg('you up?'));
    await p.tick();
    expect(prompts, isEmpty);
    expect(p.unseen, hasLength(1));
  });

  test('on a call: waits, then speaks', () async {
    status = {'call': true};
    p.add(msg('Still on?'));
    await p.tick();
    expect(spoken, isEmpty);
    status = {};
    await p.tick();
    expect(spoken, hasLength(1));
  });

  test(
    'silent phone speaks only into a headset; headset-only is respected',
    () async {
      status = {'silent': true};
      expect((await p.blocked())?.why, 'phone on silent');
      status = {'silent': true, 'headset': true};
      expect(await p.blocked(), isNull);
      p.s.proactiveHeadsetOnly = true;
      status = {};
      expect((await p.blocked())?.why, 'no headphones');
    },
  );

  test('read while Jarvis was thinking: says nothing', () async {
    p.think = (_, _) async {
      p.markSeen('k-Rahul');
      return answer;
    };
    p.add(msg('Still on?'));
    await p.tick();
    expect(spoken, isEmpty);
  });

  test('user starts talking mid-judgement: tried again later', () async {
    final think = p.think;
    p.think = (_, _) async => throw AgentCancelled();
    p.add(msg('Still on?'));
    await p.tick();
    expect(spoken, isEmpty);
    p.think = think;
    await p.tick();
    expect(spoken, hasLength(1));
  });

  test('hourly limit', () async {
    p.s.proactiveMaxPerHour = 1;
    p.add(msg('one?'));
    await p.tick();
    p.add(msg('two?', from: 'Mom'));
    await p.tick();
    expect(spoken, hasLength(1));
  });

  test('no model: says who, not what; groups stay quiet', () async {
    p.think = (_, _) async => null;
    p.add(msg('secret plan', group: true));
    await p.tick();
    expect(spoken, isEmpty);
    p.add(msg('secret plan'));
    await p.tick();
    expect(spoken.single, 'Sir, Rahul messaged you on WhatsApp.');
  });

  test('"tell him 8pm" needs a yes, even with confirmations off', () async {
    p.s.confirmActions = false;
    p.add(msg('When?'));
    await p.tick();
    expect(await tool('reply_message', {'message': '8pm'}), contains('Rahul'));
    expect(native, isEmpty);
    expect(await Pending.action.value!.run(), 'Reply sent.');
    expect(native.single, contains('8pm'));
  });

  test('names are matched loosely but not to the wrong person', () {
    final m = msg('hi');
    for (final w in ['rahul', 'Rahul on WhatsApp', 'rah']) {
      expect(m.isFrom(w), isTrue, reason: w);
    }
    for (final w in ['Mom', 'Rahulina']) {
      expect(m.isFrom(w), isFalse, reason: w);
    }
  });

  test('event reminder, once', () async {
    calendar = [
      {
        'id': 1,
        'title': 'Standup',
        'begin': t.add(const Duration(minutes: 9)).millisecondsSinceEpoch,
        'allDay': false,
        'location': '',
      },
    ];
    await p.tick();
    await p.tick();
    expect(spoken, ['Sir, Standup starts in 9 minutes.']);
  });

  test('morning briefing: once a day, when the phone is in use', () async {
    t = DateTime(2026, 12, 16, 8);
    answer = 'Good morning, sir.';
    await p.tick();
    expect(spoken, isEmpty);
    status = {'inUse': true};
    await p.tick();
    await p.tick();
    expect(spoken, ['Good morning, sir.']);
  });

  test('cloud models get no message contents unless allowed', () async {
    p.s.provider = 'groq';
    p.add(msg('private words'));
    expect(await tool('missed_messages'), isNot(contains('private words')));
    expect(p.unseen, hasLength(1));
    final h = [ChatMessage('assistant', 'private words', private: true)];
    expect(
      JarvisAgent.redactPrivate(h, p.s).single.content,
      isNot(contains('private words')),
    );
    p.s.proactiveCloud = true;
    expect(JarvisAgent.redactPrivate(h, p.s).single.content, 'private words');
    expect(ChatMessage.fromJson(h.single.toJson()).private, isTrue);
  });
}
