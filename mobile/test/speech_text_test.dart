import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/speech_text.dart';

void main() {
  test('markdown is stripped for speech', () {
    expect(
      stripMarkdownForSpeech('**Bold** and *it* `code`'),
      'Bold and it code',
    );
    expect(stripMarkdownForSpeech('## Title\n- one\n- two'), 'Title\none\ntwo');
    expect(
      stripMarkdownForSpeech('see [docs](https://x.y) now'),
      'see docs now',
    );
    expect(
      stripMarkdownForSpeech('keep snake_case here'),
      'keep snake_case here',
    );
    expect(stripMarkdownForSpeech('a ** dangling'), 'a dangling');
  });

  test('chunker: sentences only, one early clause break, decimals kept', () {
    final c = SentenceChunker();
    final out = <String>[];
    for (final tok in [
      'Okay, safe travels! ',
      'Pi is 3.14 roughly, ',
      'and that is fine. ',
      'Bye',
    ]) {
      out.addAll(c.add(tok));
    }
    final rest = c.flush();
    expect(out, [
      'Okay, safe travels!',
      'Pi is 3.14 roughly, and that is fine.',
    ]);
    expect(rest, 'Bye');
  });

  test('chunker: early clause break before first audio', () {
    final c = SentenceChunker();
    final out = c.add('Certainly, sir, the weather in London today, ');
    expect(out, ['Certainly, sir, the weather in London today,']);
    // after first emission, commas no longer split
    expect(c.add('which is mild, with light rain, '), isEmpty);
  });

  test('chunker drops whitespace-only pieces', () {
    final c = SentenceChunker();
    expect(c.add('  \n\n  '), isEmpty);
    expect(c.flush(), isNull);
  });
}
