// Text helpers for speaking LLM output — ported from the desktop fixes in
// backend/app/voice/text.py and stream.py (see voice-pipeline notes).

final _alnum = RegExp(r'[A-Za-z0-9]');

/// Strip markdown so Piper doesn't say "asterisk asterisk". Strips any run of
/// `*` (a `**` can straddle two flushes); underscores only when wrapping a word.
String stripMarkdownForSpeech(String t) {
  var s = t;
  s = s.replaceAll(RegExp(r'```[\s\S]*?```'), ' ');
  s = s.replaceAllMapped(RegExp(r'`([^`]*)`'), (m) => m.group(1) ?? '');
  s = s.replaceAllMapped(
    RegExp(r'!?\[([^\]]*)\]\([^)]*\)'),
    (m) => m.group(1) ?? '',
  );
  s = s.replaceAll(RegExp(r'^\s{0,3}#{1,6}\s*', multiLine: true), '');
  s = s.replaceAll(RegExp(r'^\s*>\s?', multiLine: true), '');
  s = s.replaceAll(RegExp(r'^\s*([-*+]|\d+[.)])\s+', multiLine: true), '');
  s = s.replaceAll(RegExp(r'^\s*\|?[\s:|-]+\|[\s:|-]*$', multiLine: true), '');
  s = s.replaceAll('|', ', ');
  s = s.replaceAll(RegExp(r'\*+'), '');
  s = s.replaceAllMapped(
    RegExp(r'(^|\s)_+(\w[^_]*?)_+(?=\s|$|[.,!?;:])'),
    (m) => '${m.group(1)}${m.group(2)}',
  );
  s = s.replaceAll(RegExp(r'https?://\S+'), 'link');
  s = s.replaceAll(RegExp(r'[ \t]+'), ' ');
  return s.trim();
}

/// Buffers streamed tokens and emits speakable chunks: whole sentences
/// (split on .!? only), plus ONE early clause break (>= 25 chars) before the
/// first audio to keep time-to-first-audio low.
class SentenceChunker {
  final _buf = StringBuffer();
  bool _emittedFirst = false;

  List<String> add(String delta) {
    _buf.write(delta);
    final out = <String>[];
    while (true) {
      final s = _buf.toString();
      var cut = _sentenceEnd(s);
      if (cut < 0 && !_emittedFirst && s.length >= 25) {
        final m = RegExp(r'[,;:](\s)')
            .allMatches(s)
            .where((m) => m.start >= 25);
        if (m.isNotEmpty) cut = m.first.start + 1;
      }
      if (cut < 0) break;
      final piece = s.substring(0, cut);
      _buf
        ..clear()
        ..write(s.substring(cut));
      if (_alnum.hasMatch(piece)) {
        out.add(piece.trim());
        _emittedFirst = true;
      }
    }
    return out;
  }

  String? flush() {
    final s = _buf.toString();
    _buf.clear();
    return _alnum.hasMatch(s) ? s.trim() : null;
  }

  /// Index just past a sentence terminator followed by whitespace or a newline
  /// paragraph break; ignores decimals like "3.14".
  static int _sentenceEnd(String s) {
    final m = RegExp(r'([.!?]+["\x27)\]]*)(\s+)|\n\s*\n').firstMatch(s);
    if (m == null) return -1;
    return m.group(1) != null ? m.start + m.group(1)!.length : m.end;
  }
}
