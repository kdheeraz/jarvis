import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  test('play_media app: Admin default unless the request names an app', () {
    final s = Settings();
    expect(mediaAppFor(s, 'play Tum Hi Ho'), 'youtube');
    s.mediaApp = 'spotify';
    expect(mediaAppFor(s, 'play Tum Hi Ho'), 'spotify');
    expect(mediaAppFor(s, 'play Kesariya on YouTube'), 'youtube');
    expect(mediaAppFor(s, 'play it on YouTube Music'), 'youtube_music');
    expect(mediaAppFor(s, 'play it on yt music'), 'youtube_music');
    s.mediaApp = 'youtube';
    expect(mediaAppFor(s, 'play Arijit Singh on Spotify'), 'spotify');
    s.mediaApp = 'custom';
    expect(mediaAppFor(s, 'play lofi'), 'youtube'); // no package yet
    s.mediaAppPackage = 'com.gaana';
    expect(mediaAppFor(s, 'play lofi'), 'pkg:com.gaana');
  });
}
