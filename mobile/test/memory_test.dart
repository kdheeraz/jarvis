import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/memory.dart';
import 'package:jarvis_mobile/settings.dart';
import 'package:jarvis_mobile/tools.dart';

void main() {
  late Directory dir;
  late File file;
  setUp(() {
    dir = Directory.systemTemp.createTempSync();
    file = File('${dir.path}/memory.json');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('facts survive a restart, can be corrected and forgotten', () async {
    final m = Memory(file);
    await m.remember('The user\'s wife is called Priya.');
    await m.remember('The user is  vegetarian.');
    expect(await m.remember('the user is vegetarian.'), startsWith('Already'));
    await m.remember('The user eats fish.', replaces: 2);
    final again = Memory(file);
    await again.load();
    expect(again.facts, [
      'The user\'s wife is called Priya.',
      'The user eats fish.',
    ]);
    expect(again.describe(), contains('2. The user eats fish.'));
    await again.forget(1);
    expect(await again.forget(9), contains('no such'));
    final third = Memory(file);
    await third.load();
    expect(third.facts, ['The user eats fish.']);
    await third.clear();
    expect(third.describe(), '');
  });

  test('stays small', () async {
    final m = Memory(file);
    expect(await m.remember('x' * 200), contains('Too long'));
    for (var i = 0; i < Memory.maxFacts; i++) {
      await m.remember('fact $i');
    }
    expect(await m.remember('one more'), contains('full'));
    expect(m.facts, hasLength(Memory.maxFacts));
  });

  test('switched off: no memory tools', () {
    bool has(Settings s) => activeTools(s).any((t) => t.name == 'remember');
    expect(has(Settings()), isTrue);
    expect(has(Settings()..memory = false), isFalse);
  });
}
