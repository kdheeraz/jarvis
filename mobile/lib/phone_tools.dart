import 'dart:convert';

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

/// Null when [p] is granted, else why not (for the model to tell the user).
Future<String?> _permProblem(Permission p, String name) async {
  try {
    // Only ask when needed: the plugin throws if another request is still
    // open, even for a permission that is already granted.
    if (await p.status.isGranted) return null;
    // A dismissed dialog may never answer, so don't wait for ever.
    final st = await p.request().timeout(const Duration(seconds: 60));
    if (st.isGranted) return null;
    return '$name permission denied. The user can allow it in Android '
        'Settings → Apps → Jarvis → Permissions.';
  } catch (e) {
    log('$name permission request failed: $e');
    return '$name permission could not be requested. Ask the user to allow it '
        'in Android Settings → Apps → Jarvis → Permissions.';
  }
}

/// Contacts matching [query], or the reason the lookup itself failed.
Future<({List<Map> list, String? problem})> _findContacts(String query) async {
  final denied = await _permProblem(Permission.contacts, 'Contacts');
  if (denied != null) return (list: const <Map>[], problem: denied);
  final r = await _act('findContacts', {'query': query});
  if (r['ok'] != true) {
    return (
      list: const <Map>[],
      problem: 'Contact lookup failed: ${r['message']}',
    );
  }
  final list = ((r['contacts'] as List?) ?? []).cast<Map>();
  return (
    list: list,
    problem: list.isEmpty ? 'No contact matches "$query".' : null,
  );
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
  if (who.isEmpty) {
    return (number: null, label: who, problem: 'No contact name was given.');
  }
  final found = await _findContacts(who);
  if (found.problem != null) {
    return (number: null, label: who, problem: found.problem);
  }
  final list = found.list;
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
      final denied = await _permProblem(Permission.phone, 'Phone');
      if (denied != null) return denied;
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
      final denied = await _permProblem(Permission.sms, 'SMS');
      if (denied != null) return denied;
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
      final name = '${a['name'] ?? ''}'.trim();
      if (name.isEmpty) return 'No contact name was given.';
      final found = await _findContacts(name);
      if (found.problem != null) return found.problem!;
      return found.list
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
        'given words instead of a URL. Never use this to play music or '
        'videos — use play_media for that.',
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
    'Set an alarm at a time (24-hour clock). It rings at the next time that '
        'clock time comes round, so "tomorrow morning" needs no date — just '
        'the hour and minute.',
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
    'Play (or replay) music or a video — a song, artist, album, playlist or YouTube '
        'video — in the phone\'s music/video app, starting playback '
        'immediately. Use this whenever the user wants to play, listen to or '
        'watch something (not open_in_chrome). The user\'s default app is '
        '${_mediaAppLabel(s)}.',
    {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description':
              'Just what to play (song, artist, video title), '
              'without the app name, e.g. "Tum Hi Ho Arijit Singh"',
        },
        'app': {
          'type': 'string',
          'enum': ['youtube', 'youtube_music', 'spotify'],
          'description':
              'Only when the user explicitly names an app for this '
              'request; otherwise leave it out to use their default '
              '(${_mediaAppLabel(s)}).',
        },
      },
      'required': ['query'],
    },
    (a) async => playMediaAction(s, '${a['query']}', app: a['app'] as String?),
  ),
];

/// play_media's work, shared with open_in_chrome's YouTube redirect.

/// Looks up and plays [query] in [app] (or the Admin default).
Future<String> playMediaAction(Settings s, String query, {String? app}) async {
  final q = query.trim();
  final target = resolveMediaApp(s, app);
  log('play_media "$q" via $target${app == null ? ' (default)' : ' (asked)'}');
  final id = target == 'youtube' || target == 'youtube_music'
      ? await youtubeTopVideo(q)
      : null;
  final r = await _act('playMedia', {'query': q, 'app': target, 'videoId': id});
  return '${r['message']}';
}

/// First YouTube video for [query] (videos only), so the app can open it
/// directly and it auto-plays. Null if not found.
///
/// Uses YouTube's own search API and stops reading at the first video id,
/// which arrives within ~3 KB — fast on mobile data. Falls back to the
/// results page (~1 MB) if the API call fails.
Future<String?> youtubeTopVideo(String query) async {
  final sw = Stopwatch()..start();
  final api = await _firstVideoId(
    query,
    http.Request(
        'POST',
        Uri.parse(
          'https://www.youtube.com/youtubei/v1/search?prettyPrint=false',
        ),
      )
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        'context': {
          'client': {
            'clientName': 'WEB',
            'clientVersion': '2.20241201.00.00',
            'hl': 'en',
            'gl': 'IN',
          },
        },
        'query': query,
        'params': 'EgIQAQ%3D%3D', // videos only
      }),
  );
  if (api != null) {
    log('YouTube lookup "$query" → $api (${sw.elapsedMilliseconds} ms)');
    return api;
  }
  final page = await _firstVideoId(
    query,
    http.Request(
        'GET',
        Uri.https('www.youtube.com', '/results', {
          'search_query': query,
          'sp': 'EgIQAQ==',
          'hl': 'en',
          'gl': 'IN',
        }),
      )
      ..headers.addAll({
        // Desktop UA: a mobile one is redirected to m.youtube.com.
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36',
        'Accept-Language': 'en',
        'Cookie': 'CONSENT=YES+1; SOCS=CAI',
      }),
  );
  log('YouTube lookup "$query" (page) → $page (${sw.elapsedMilliseconds} ms)');
  return page;
}

Future<String?> _firstVideoId(String query, http.Request req) async {
  final client = http.Client();
  final what = req.method == 'POST' ? 'api' : 'page';
  try {
    final res = await client.send(req).timeout(const Duration(seconds: 8));
    if (res.statusCode != 200) {
      log('YouTube $what lookup "$query": HTTP ${res.statusCode}');
      return null;
    }
    final re = RegExp(r'"videoId":"([A-Za-z0-9_-]{11})"');
    final buf = StringBuffer();
    var bytes = 0;
    await for (final chunk
        in res.stream
            .timeout(const Duration(seconds: 12))
            .transform(const Utf8Decoder(allowMalformed: true))) {
      bytes += chunk.length;
      buf.write(chunk);
      final m = re.firstMatch(buf.toString());
      if (m != null) return m.group(1);
      if (bytes > 3 << 20) break;
    }
    log('YouTube $what lookup "$query": no video in ${bytes ~/ 1024} KB');
    return null;
  } catch (e) {
    log('YouTube $what lookup "$query" failed: $e');
    return null;
  } finally {
    client.close();
  }
}

/// Android target for play_media: the app the model asked for (because the
/// user named it), else the default chosen in Admin.
/// Returns youtube | youtube_music | spotify | pkg:`<android package>`.
String resolveMediaApp(Settings s, String? requested) {
  if (requested != null && requested.isNotEmpty) return requested;
  if (s.mediaApp == 'custom') {
    final p = s.mediaAppPackage.trim();
    return p.isEmpty ? 'youtube' : 'pkg:$p';
  }
  return s.mediaApp;
}

String _mediaAppLabel(Settings s) => switch (s.mediaApp) {
  'youtube_music' => 'YouTube Music',
  'spotify' => 'Spotify',
  'custom' => s.mediaAppPackage.isEmpty ? 'YouTube' : s.mediaAppPackage,
  _ => 'YouTube',
};
