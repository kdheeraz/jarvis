// Network checks for the free info tools. Run with: NET=1 flutter test test/info_tools_test.dart
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/info_tools.dart';
import 'package:jarvis_mobile/settings.dart';
import 'package:jarvis_mobile/tools.dart';

void main() {
  final net = Platform.environment['NET'] == '1';
  setUpAll(() => HttpOverrides.global = null);

  Future<String> run(Tool t, Map<String, dynamic> a) async {
    final sw = Stopwatch()..start();
    final r = await t.run(a);
    // ignore: avoid_print
    print('[${t.name} $a] ${sw.elapsedMilliseconds}ms\n$r\n');
    return r;
  }

  test('web_search (DuckDuckGo)', () async {
    final t = activeTools(Settings()).firstWhere((t) => t.name == 'web_search');
    final r = await run(t, {'query': 'who won the IPL 2026 final'});
    // DuckDuckGo may bot-check this network; then it must point to the
    // other free tools instead.
    expect(
      r.contains('Search results') || r.contains('wikipedia tool'),
      isTrue,
    );
  }, skip: !net);
  test('wikipedia', () async {
    expect(await run(wikipediaTool, {'topic': 'Taj Mahal'}), contains('Agra'));
  }, skip: !net);
  test('weather: named place', () async {
    expect(
      await run(weatherTool, {'place': 'Mumbai', 'days': 2}),
      contains('°C'),
    );
  }, skip: !net);
  test('weather: here', () async {
    expect(await run(weatherTool, {}), contains('approximate'));
  }, skip: !net);
  test('news: top + topic', () async {
    expect(await run(newsTool, {}), contains('Top headlines'));
    expect(await run(newsTool, {'topic': 'ISRO'}), contains('- '));
  }, skip: !net);
}
