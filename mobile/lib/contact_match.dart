/// Finding the contact the user meant. Names arrive from speech recognition,
/// so spelling varies ("Dheeraj" / "Dhiraj"); but a wrong match calls a
/// stranger, so anything short of a clear match must be confirmed.
library;

class Contact {
  Contact(this.id, this.name, this.number, this.label, {this.primary = false});
  factory Contact.fromMap(Map m) => Contact(
    '${m['id'] ?? m['name']}',
    '${m['name']}',
    '${m['number']}',
    '${m['label'] ?? ''}',
    primary: m['primary'] == true,
  );
  final String id, name, number, label;
  final bool primary;
}

/// At or above this the name itself was said; below, it's a guess.
const sureScore = 85;

String digitsOf(String s) => s.replaceAll(RegExp(r'\D'), '');

/// Same line, with or without country code or leading zero.
bool sameNumber(String a, String b) {
  final x = digitsOf(a), y = digitsOf(b);
  if (x.isEmpty || y.isEmpty) return false;
  if (x.length < 10 || y.length < 10) return x == y;
  return x.substring(x.length - 10) == y.substring(y.length - 10);
}

List<String> _words(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r"['’.]"), '')
    .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), ' ')
    .trim()
    .split(' ')
    .where((w) => w.isNotEmpty)
    .toList();

/// Spelling-independent key, tuned for Indian names written in Latin letters.
String soundKey(String w) {
  var s = w;
  for (final (a, b) in const [
    ('ee', 'i'),
    ('ey', 'i'),
    ('ea', 'i'),
    ('oo', 'u'),
    ('ou', 'u'),
    ('ck', 'k'), //
    ('ph', 'f'), ('sh', 's'), ('th', 't'), ('dh', 'd'), ('bh', 'b'),
    ('kh', 'k'), ('gh', 'g'), ('jh', 'j'), ('w', 'v'), ('z', 'j'),
    ('q', 'k'), ('y', 'i'),
  ]) {
    s = s.replaceAll(a, b);
  }
  s = s.replaceAllMapped(RegExp(r'(.)\1+'), (m) => m.group(1)!);
  return s.length > 3 ? s.replaceFirst(RegExp(r'h$'), '') : s;
}

const _family = [
  {'mom', 'mum', 'mummy', 'mommy', 'mother', 'maa', 'ma', 'amma', 'mumma'},
  {'dad', 'daddy', 'papa', 'father', 'appa', 'baba', 'pappa'},
  {'wife', 'wifey'},
  {'husband', 'hubby'},
];

bool _sameRelative(String a, String b) =>
    _family.any((g) => g.contains(a) && g.contains(b));

int _distance(String a, String b) {
  var prev = List.generate(b.length + 1, (i) => i);
  for (var i = 1; i <= a.length; i++) {
    final cur = [i, ...List.filled(b.length, 0)];
    for (var j = 1; j <= b.length; j++) {
      final sub = prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1);
      final gap = 1 + (prev[j] < cur[j - 1] ? prev[j] : cur[j - 1]);
      cur[j] = sub < gap ? sub : gap;
    }
    prev = cur;
  }
  return prev.last;
}

/// How well one spoken word fits one word of a name, 0..90.
int _wordScore(String q, String n) {
  if (q == n) return 90;
  if (_sameRelative(q, n)) return 75;
  final a = soundKey(q), b = soundKey(n);
  if (a == b && a.length >= 3) return 80;
  if (q.length >= 3 && n.startsWith(q)) return 70;
  // One slip in a longer word; the first sound must agree.
  if (a.length >= 5 && b.length >= 5 && a[0] == b[0] && _distance(a, b) == 1) {
    return 60;
  }
  return 0;
}

/// 0 = not this contact, 100 = exactly this name.
int nameScore(String query, String name) {
  final q = _words(query), n = _words(name);
  if (q.isEmpty || n.isEmpty) return 0;
  if (q.join(' ') == n.join(' ')) return 100;
  if (q.join() == n.join()) return 95;
  // Every spoken word must fit a different word of the name.
  final left = [...n];
  var worst = 90;
  for (final w in q) {
    var best = 0, at = -1;
    for (var i = 0; i < left.length; i++) {
      final sc = _wordScore(w, left[i]);
      if (sc > best) (best, at) = (sc, i);
    }
    if (best == 0) {
      // "Rahul Sharma" said, saved as just "Rahul": possible, never certain.
      return q.length > n.length && n.every(q.contains) ? 50 : 0;
    }
    left.removeAt(at);
    if (best < worst) worst = best;
  }
  return worst;
}

/// Best-matching contacts first; only those as good as the best one.
({List<Contact> hits, int score}) matchContacts(
  String query,
  List<Contact> all,
) {
  var best = 0;
  final hits = <Contact>[];
  for (final c in all) {
    final sc = nameScore(query, c.name);
    if (sc == 0 || sc < best) continue;
    if (sc > best) {
      best = sc;
      hits.clear();
    }
    hits.add(c);
  }
  return (hits: hits, score: best);
}
