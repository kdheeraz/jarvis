import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  test('play_media: app the model asked for, else the Admin default', () {
    final s = Settings();
    expect(resolveMediaApp(s, null), 'youtube');
    expect(resolveMediaApp(s, 'spotify'), 'spotify');
    s.mediaApp = 'youtube_music';
    expect(resolveMediaApp(s, null), 'youtube_music');
    expect(resolveMediaApp(s, 'youtube'), 'youtube');
    s.mediaApp = 'custom';
    expect(resolveMediaApp(s, null), 'youtube'); // no package yet
    s.mediaAppPackage = 'com.gaana';
    expect(resolveMediaApp(s, null), 'pkg:com.gaana');
  });
}
