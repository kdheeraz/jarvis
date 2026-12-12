import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:http/http.dart' as http;

import 'log.dart';
import 'settings.dart';
import 'tools.dart';

const _ch = MethodChannel('jarvis/actions');

Future<Map> _act(String method, Map<String, dynamic> args) async {
  final r = await _ch.invokeMethod<Map>(method, args) ?? {'ok': false};
  log('action $method → ${r['message']}');
  return r;
}

Future<bool> _perm(Permission p) async {
  final st = await p.request();
  return st.isGranted;
}

/// An action that changes something in the real world (call / SMS). The app —
/// not the LLM — holds it until the user explicitly says yes.
class PendingAction {
  PendingAction(this.summary, this.run);
  final String summary; // e.g. "Call Mom (Mobile, +91 98…)"
  final Future<String> Function() run;
}

class Pending {
  static final action = ValueNotifier<PendingAction?>(null);

  // A "yes" must consist ONLY of confirmation words, so "call mom instead"
  // or "yes but text her" never confirms a pending "Call Dad".
  static const _yesVocab = {
    'yes',
    'yeah',
    'yep',
    'yup',
    'ya',
    'yea',
    'sure',
    'ok',
    'okay',
    'go',
    'ahead',
    'do',
    'it',
    'call',
    'send',
    'confirm',
    'confirmed',
    'please',
    'haan',
    'han',
    'ha',
    'ji',
    'theek',
    'hai',
    'correct',
    'right',
    'him',
    'her',
    'them',
    'that',
    'sounds',
    'good',
    'fine',
    'absolutely',
    'definitely',
    'sir',
    'jarvis',
    'now',
    'alright',
    'all',
  };
  static const _yesStrong = {
    'yes',
    'yeah',
    'yep',
    'yup',
    'ya',
    'yea',
    'sure',
    'ok',
    'okay',
    'go',
    'do',
    'call',
    'send',
    'confirm',
    'confirmed',
    'haan',
    'han',
    'ha',
    'ji',
    'correct',
    'right',
    'absolutely',
    'definitely',
    'alright',
    'fine',
  };
  static final _no = RegExp(
    r"^\s*(no|nope|nah|cancel|stop|don'?t|dont|wait|never ?mind|nahi|mat)\b",
    caseSensitive: false,
  );

  static bool isYes(String t) {
    final words = t
        .toLowerCase()
        .replaceAll(RegExp(r"[^a-z\s']"), ' ')
        .replaceAll("'", '')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.isEmpty || words.length > 6) return false;
    return words.every(_yesVocab.contains) && words.any(_yesStrong.contains);
  }

  static bool isNo(String t) => _no.hasMatch(t);
}

final _digitsRe = RegExp(r'^[+\d][\d\s\-()]{5,}$');

/// Resolve "mom" / "+91 98…" to a single number, or explain what's ambiguous.
Future<({String? number, String label, String? problem})> _resolve(
  String who,
) async {
  who = who.trim();
  if (_digitsRe.hasMatch(who)) {
    return (
      number: who.replaceAll(RegExp(r'[\s\-()]'), ''),
      label: who,
      problem: null,
    );
  }
  if (!await _perm(Permission.contacts)) {
    return (number: null, label: who, problem: 'Contacts permission denied.');
  }
  final r = await _act('findContacts', {'query': who});
  final list = ((r['contacts'] as List?) ?? []).cast<Map>();
  if (list.isEmpty) {
    return (number: null, label: who, problem: 'No contact matches "$who".');
  }
  final names = list.map((c) => c['name']).toSet();
  // Prefer an exact (case-insensitive) name match when several people match.
  var pool = list;
  if (names.length > 1) {
    final exact = list
        .where((c) => (c['name'] as String).toLowerCase() == who.toLowerCase())
        .toList();
    if (exact.isEmpty) {
      return (
        number: null,
        label: who,
        problem:
            'Several contacts match "$who": ${names.take(8).join(', ')}. '
            'Ask the user which one.',
      );
    }
    pool = exact;
  }
  // One person: primary number, else mobile, else the first.
  final pick = pool.firstWhere(
    (c) => c['primary'] == true,
    orElse: () => pool.firstWhere(
      (c) => '${c['label']}'.toLowerCase().contains('mobile'),
      orElse: () => pool.first,
    ),
  );
  final others = pool.length - 1;
  return (
    number: pick['number'] as String,
    label:
        '${pick['name']} (${pick['label']}, ${pick['number']})'
        '${others > 0 ? ' — $others other number(s) on file' : ''}',
    problem: null,
  );
}

Future<String> _confirmOrRun(Settings s, PendingAction a) async {
  if (!s.confirmActions) return '${a.summary}: ${await a.run()}';
  Pending.action.value = a;
  return 'CONFIRMATION REQUIRED. Ask the user exactly one short question: '
      '"${a.summary}?" and stop. Do NOT call this tool again — the app '
      'executes it itself when the user says yes.';
}

List<Tool> phoneTools(Settings s) => [
  Tool(
    'call_contact',
    'Place a phone call to a contact name or a phone number.',
    {
      'type': 'object',
      'properties': {
        'who': {'type': 'string', 'description': 'Contact name or number'},
      },
      'required': ['who'],
    },
    (a) async {
      final r = await _resolve('${a['who'] ?? ''}');
      if (r.problem != null) return r.problem!;
      if (!await _perm(Permission.phone)) return 'Phone permission denied.';
      return _confirmOrRun(
        s,
        PendingAction('Call ${r.label}', () async {
          final x = await _act('call', {'number': r.number});
          return x['ok'] == true ? 'Calling.' : 'Call failed: ${x['message']}';
        }),
      );
    },
  ),
  Tool(
    'send_sms',
    'Send an SMS text message to a contact or number.',
    {
      'type': 'object',
      'properties': {
        'who': {'type': 'string', 'description': 'Contact name or number'},
        'message': {'type': 'string', 'description': 'Message text'},
      },
      'required': ['who', 'message'],
    },
    (a) async {
      final r = await _resolve('${a['who'] ?? ''}');
      if (r.problem != null) return r.problem!;
      if (!await _perm(Permission.sms)) return 'SMS permission denied.';
      final text = '${a['message'] ?? ''}';
      return _confirmOrRun(
        s,
        PendingAction('Text ${r.label}: "$text"', () async {
          final x = await _act('sms', {'number': r.number, 'text': text});
          return x['ok'] == true
              ? 'Message sent.'
              : 'SMS failed: ${x['message']}';
        }),
      );
    },
  ),
  Tool(
    'whatsapp_message',
    'Open WhatsApp with a message pre-filled for a contact (the user '
        'taps send). Omit "who" to pick the chat in WhatsApp.',
    {
      'type': 'object',
      'properties': {
        'who': {'type': 'string', 'description': 'Contact name or number'},
        'message': {'type': 'string'},
      },
      'required': ['message'],
    },
    (a) async {
      String? number;
      final who = '${a['who'] ?? ''}'.trim();
      if (who.isNotEmpty) {
        final r = await _resolve(who);
        if (r.problem != null) return r.problem!;
        number = r.number;
      }
      final x = await _act('whatsapp', {
        'number': number,
        'text': '${a['message']}',
      });
      return '${x['message']}';
    },
  ),
  Tool(
    'find_contact',
    'Look up phone numbers for a contact name.',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    (a) async {
      if (!await _perm(Permission.contacts)) {
        return 'Contacts permission denied.';
      }
      final r = await _act('findContacts', {'query': '${a['name']}'});
      final list = ((r['contacts'] as List?) ?? []).cast<Map>();
      if (list.isEmpty) return 'No contact matches "${a['name']}".';
      return list
          .map((c) => '${c['name']} — ${c['label']}: ${c['number']}')
          .join('\n');
    },
  ),
  Tool(
    'open_app',
    'Open an installed app by name (e.g. Spotify, Camera).',
    {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
      },
      'required': ['name'],
    },
    (a) async =>
        '${(await _act('openApp', {'name': '${a['name']}'}))['message']}',
  ),
  Tool(
    'open_in_chrome',
    'Open a website in Chrome, or run a Google search in Chrome when '
        'given words instead of a URL.',
    {
      'type': 'object',
      'properties': {
        'url_or_query': {'type': 'string'},
      },
      'required': ['url_or_query'],
    },
    (a) async {
      final q = '${a['url_or_query'] ?? ''}'.trim();
      final isUrl = RegExp(r'^(https?://)?[\w-]+(\.[\w-]+)+(/\S*)?$')
          .hasMatch(q);
      final url = isUrl
          ? (q.startsWith('http') ? q : 'https://$q')
          : 'https://www.google.com/search?q=${Uri.encodeQueryComponent(q)}';
      return '${(await _act('openUrl', {'url': url}))['message']}';
    },
  ),
  Tool(
    'navigate',
    'Start Google Maps navigation to a place or address.',
    {
      'type': 'object',
      'properties': {
        'destination': {'type': 'string'},
        'mode': {
          'type': 'string',
          'enum': ['driving', 'walking', 'bicycling', 'two-wheeler', 'transit'],
        },
      },
      'required': ['destination'],
    },
    (a) async {
      const modes = {
        'driving': 'd',
        'walking': 'w',
        'bicycling': 'b',
        'two-wheeler': 'l',
        'transit': 'r',
      };
      final x = await _act('navigate', {
        'destination': '${a['destination']}',
        'mode': modes['${a['mode'] ?? 'driving'}'] ?? 'd',
      });
      return '${x['message']}';
    },
  ),
  Tool(
    'set_alarm',
    'Set an alarm at a time (24-hour clock).',
    {
      'type': 'object',
      'properties': {
        'hour': {'type': 'integer', 'description': '0-23'},
        'minute': {'type': 'integer', 'description': '0-59'},
        'label': {'type': 'string'},
      },
      'required': ['hour', 'minute'],
    },
    (a) async {
      final x = await _act('alarm', {
        'hour': (a['hour'] as num?)?.toInt() ?? 7,
        'minute': (a['minute'] as num?)?.toInt() ?? 0,
        'label': '${a['label'] ?? ''}',
      });
      return '${x['message']}';
    },
  ),
  Tool(
    'set_timer',
    'Start a countdown timer.',
    {
      'type': 'object',
      'properties': {
        'seconds': {'type': 'integer'},
        'label': {'type': 'string'},
      },
      'required': ['seconds'],
    },
    (a) async {
      final x = await _act('timer', {
        'seconds': (a['seconds'] as num?)?.toInt() ?? 60,
        'label': '${a['label'] ?? ''}',
      });
      return '${x['message']}';
    },
  ),
  Tool(
    'add_calendar_event',
    'Open the calendar with a new event filled in (the user taps save). '
        'Use datetime_tool first if you need today\'s date.',
    {
      'type': 'object',
      'properties': {
        'title': {'type': 'string'},
        'start': {
          'type': 'string',
          'description': 'Local start time, ISO format YYYY-MM-DDTHH:MM',
        },
        'duration_minutes': {'type': 'integer'},
        'location': {'type': 'string'},
      },
      'required': ['title', 'start'],
    },
    (a) async {
      var start = '${a['start']}';
      if (RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d$').hasMatch(start)) {
        start += ':00';
      }
      final x = await _act('calendar', {
        'title': '${a['title']}',
        'start': start,
        'minutes': (a['duration_minutes'] as num?)?.toInt() ?? 60,
        'location': '${a['location'] ?? ''}',
      });
      return '${x['message']}';
    },
  ),
  Tool(
    'play_media',
    'Play a song, artist, album or video. Starts playback immediately.',
    {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description': 'What to play, e.g. "Tum Hi Ho Arijit Singh"',
        },
      },
      'required': ['query'],
    },
    (a) async {
      var q = '${a['query']}'.trim();
      final app = mediaAppFor(s, PhoneContext.userText);
      // "on Spotify" etc. is a routing hint, not part of the song name.
      q = q
          .replaceAll(
            RegExp(
              r'\b(on|in|using|with)\s+(spotify|youtube music|yt music|youtube)\b',
              caseSensitive: false,
            ),
            '',
          )
          .trim();
      log('play_media "$q" via $app');
      final id = app == 'youtube' || app == 'youtube_music'
          ? await youtubeTopVideo(q)
          : null;
      final r = await _act('playMedia', {
        'query': q,
        'app': app,
        'videoId': id,
      });
      return '${r['message']}';
    },
  ),
];

/// First YouTube video for [query] (videos only — no channels/shorts shelves),
/// so the app can open it directly and it auto-plays. Null if not found.
Future<String?> youtubeTopVideo(String query) async {
  try {
    final uri = Uri.https('www.youtube.com', '/results', {
      'search_query': query,
      'sp': 'EgIQAQ==',
      'hl': 'en',
    });
    final r = await http
        .get(
          uri,
          headers: {
            'User-Agent':
                'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) '
                'Chrome/131.0 Mobile Safari/537.36',
            'Accept-Language': 'en',
            'Cookie': 'CONSENT=YES+1',
          },
        )
        .timeout(const Duration(seconds: 6));
    if (r.statusCode != 200) return null;
    final m = RegExp(r'"videoId":"([A-Za-z0-9_-]{11})"').firstMatch(r.body);
    log('YouTube lookup "$query" → ${m?.group(1)}');
    return m?.group(1);
  } catch (e) {
    log('YouTube lookup failed: $e');
    return null;
  }
}

/// What the user actually said this turn (set by the agent). Tools use it to
/// honour explicit choices like "on Spotify" without trusting the model.
class PhoneContext {
  static String userText = '';
}

/// App for play_media: an app named in the request wins, else Admin's choice.
/// Returns youtube | youtube_music | spotify | pkg:`<android package>`.
String mediaAppFor(Settings s, String said) {
  final t = said.toLowerCase();
  if (t.contains('spotify')) return 'spotify';
  if (RegExp(r'\b(youtube|yt) music\b').hasMatch(t)) return 'youtube_music';
  if (t.contains('youtube')) return 'youtube';
  if (s.mediaApp == 'custom') {
    final p = s.mediaAppPackage.trim();
    return p.isEmpty ? 'youtube' : 'pkg:$p';
  }
  return s.mediaApp;
}
