import 'dart:convert';
import 'dart:io' show Platform;

import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;

import 'tools.dart';

/// Free, keyless information tools: Wikipedia, weather (Open-Meteo) and news
/// (Google News RSS). All run straight from the phone.
List<Tool> infoTools() => [wikipediaTool, weatherTool, newsTool];

const _timeout = Duration(seconds: 12);
const _ua = {'User-Agent': 'JarvisMobile/1.0 (personal assistant app)'};

Future<dynamic> _json(Uri u) async {
  final r = await http.get(u, headers: _ua).timeout(_timeout);
  if (r.statusCode != 200) throw Exception('HTTP ${r.statusCode}');
  return jsonDecode(utf8.decode(r.bodyBytes));
}

// ---------------------------------------------------------------- Wikipedia

final wikipediaTool = Tool(
  'wikipedia',
  'Look up a person, place, thing, event or concept on Wikipedia and get a '
      'short factual summary. Best for "who is / what is / tell me about" '
      'questions on established facts. For recent news or live data use '
      'web_search or news instead.',
  {
    'type': 'object',
    'properties': {
      'topic': {
        'type': 'string',
        'description': 'The subject to look up, e.g. "Taj Mahal"',
      },
    },
    'required': ['topic'],
  },
  (a) async {
    final q = '${a['topic'] ?? ''}'.trim();
    try {
      return await wikipediaSummary(q);
    } catch (e) {
      return 'Wikipedia lookup failed: $e';
    }
  },
);

Future<String> wikipediaSummary(String q) async {
  final hits = await _json(
    Uri.https('en.wikipedia.org', '/w/rest.php/v1/search/page', {
      'q': q,
      'limit': '3',
    }),
  );
  final pages = (hits['pages'] as List?) ?? const [];
  if (pages.isEmpty) return 'No Wikipedia article found for "$q".';
  final key = pages.first['key'] as String;
  final d = await _json(
    Uri.https('en.wikipedia.org', '/api/rest_v1/page/summary/$key'),
  );
  final also = [for (final p in pages.skip(1)) p['title']].join(', ');
  return '${d['title']}: ${d['extract']}'
      '${also.isEmpty ? '' : '\n(Other matching articles: $also)'}';
}

// ------------------------------------------------------------------ Weather

final weatherTool = Tool(
  'weather',
  'Current weather and the forecast for today, tomorrow and the next days. '
      'It finds the user\'s location by itself: never ask where they are — '
      'only pass "place" when they name somewhere.',
  {
    'type': 'object',
    'properties': {
      'place': {
        'type': 'string',
        'description':
            'Only if the user names a city or place, e.g. "Mumbai". '
            'Leave out otherwise.',
      },
      'days': {
        'type': 'integer',
        'description': 'Days of forecast counting today, 1–7 (default 3)',
      },
    },
  },
  (a) async {
    try {
      final days = ((a['days'] as num?)?.toInt() ?? 3).clamp(3, 7);
      return await weatherReport('${a['place'] ?? ''}'.trim(), days);
    } catch (e) {
      return 'Weather lookup failed: $e';
    }
  },
);

Future<String> weatherReport(String place, int days) async {
  double lat, lon;
  String name;
  if (place.isEmpty) {
    final here = await UserPlace.refresh();
    if (here == null) throw Exception('could not find your location');
    (lat, lon, name) = (here.lat, here.lon, '${here.name} (approximate)');
  } else {
    final g = await _json(
      Uri.https('geocoding-api.open-meteo.com', '/v1/search', {
        'name': place,
        'count': '1',
      }),
    );
    final r = (g['results'] as List?) ?? const [];
    if (r.isEmpty) return 'Couldn\'t find a place called "$place".';
    lat = (r.first['latitude'] as num).toDouble();
    lon = (r.first['longitude'] as num).toDouble();
    name = [
      r.first['name'],
      r.first['admin1'],
      r.first['country'],
    ].whereType<String>().toSet().join(', ');
  }
  final w = await _json(
    Uri.https('api.open-meteo.com', '/v1/forecast', {
      'latitude': '$lat',
      'longitude': '$lon',
      'current':
          'temperature_2m,apparent_temperature,relative_humidity_2m,'
          'weather_code,wind_speed_10m,precipitation',
      'daily':
          'weather_code,temperature_2m_max,temperature_2m_min,'
          'precipitation_probability_max',
      'timezone': 'auto',
      'forecast_days': '$days',
    }),
  );
  final c = w['current'];
  final b = StringBuffer(
    'Weather in $name now: ${_wmo(c['weather_code'])}, '
    '${c['temperature_2m']}°C (feels like ${c['apparent_temperature']}°C), '
    'humidity ${c['relative_humidity_2m']}%, wind ${c['wind_speed_10m']} km/h.',
  );
  final d = w['daily'];
  for (var i = 0; i < (d['time'] as List).length; i++) {
    final rain = (d['precipitation_probability_max'] as List)[i];
    b.write(
      '\n${_dayName(i, d['time'][i] as String)}: ${_wmo(d['weather_code'][i])}, '
      '${d['temperature_2m_min'][i]}–${d['temperature_2m_max'][i]}°C'
      '${rain == null ? '' : ', $rain% chance of rain'}.',
    );
  }
  return b.toString();
}

String _dayName(int i, String iso) {
  if (i == 0) return 'Today';
  if (i == 1) return 'Tomorrow';
  const days = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];
  final d = DateTime.tryParse(iso);
  return d == null ? iso : '${days[d.weekday - 1]} $iso';
}

String _wmo(dynamic code) => switch ((code as num?)?.toInt() ?? -1) {
  0 => 'clear sky',
  1 => 'mainly clear',
  2 => 'partly cloudy',
  3 => 'overcast',
  45 || 48 => 'fog',
  51 || 53 || 55 => 'drizzle',
  56 || 57 => 'freezing drizzle',
  61 => 'light rain',
  63 => 'rain',
  65 => 'heavy rain',
  66 || 67 => 'freezing rain',
  71 || 73 || 75 || 77 => 'snow',
  80 || 81 => 'rain showers',
  82 => 'violent rain showers',
  85 || 86 => 'snow showers',
  95 => 'thunderstorm',
  96 || 99 => 'thunderstorm with hail',
  _ => 'unknown conditions',
};

// --------------------------------------------------------------------- News

final newsTool = Tool(
  'news',
  'Latest news headlines from Google News, either top stories or about a '
      'topic, person or place.',
  {
    'type': 'object',
    'properties': {
      'topic': {
        'type': 'string',
        'description':
            'A specific subject the user asked about, e.g. "ISRO" or '
            '"cricket". Leave out for general/today\'s top stories.',
      },
    },
  },
  (a) async {
    try {
      return await newsHeadlines('${a['topic'] ?? ''}'.trim());
    } catch (e) {
      return 'News lookup failed: $e';
    }
  },
);

/// Region from the phone's locale (en_IN → IN), defaulting to US English.
({String hl, String gl}) _region() {
  final parts = Platform.localeName.split(RegExp('[_.-]'));
  final gl = parts.length > 1 && parts[1].length == 2
      ? parts[1].toUpperCase()
      : 'US';
  return (hl: 'en-$gl', gl: gl);
}

Future<String> newsHeadlines(String topic, {int n = 6}) async {
  final r = _region();
  final q = {'hl': r.hl, 'gl': r.gl, 'ceid': '${r.gl}:en'};
  final u = topic.isEmpty
      ? Uri.https('news.google.com', '/rss', q)
      : Uri.https('news.google.com', '/rss/search', {...q, 'q': topic});
  final res = await http.get(u, headers: _ua).timeout(_timeout);
  if (res.statusCode != 200) throw Exception('HTTP ${res.statusCode}');
  final doc = html.parse(utf8.decode(res.bodyBytes));
  final items = doc.getElementsByTagName('item').take(n).toList();
  if (items.isEmpty) {
    return 'No news found${topic.isEmpty ? '' : ' about "$topic"'}.';
  }
  final b = StringBuffer(
    topic.isEmpty ? 'Top headlines:' : 'News about "$topic":',
  );
  for (final it in items) {
    final title = it.getElementsByTagName('title').first.text.trim();
    final date = it.getElementsByTagName('pubdate').firstOrNull?.text.trim();
    b.write('\n- $title${date == null ? '' : ' ($date)'}');
  }
  return b.toString();
}

/// The user's approximate location from their network (no GPS permission),
/// looked up at most once an hour. Given to the model as context so it
/// knows where "here" is.
class UserPlace {
  static ({double lat, double lon, String name})? _here;
  static DateTime _at = DateTime(2000);

  static String? get name => _here?.name;

  static Future<({double lat, double lon, String name})?> refresh() async {
    if (_here != null &&
        DateTime.now().difference(_at) < const Duration(hours: 1)) {
      return _here;
    }
    try {
      final ip = await _json(Uri.https('ipwho.is', '/'));
      if (ip['success'] == true) {
        _here = (
          lat: (ip['latitude'] as num).toDouble(),
          lon: (ip['longitude'] as num).toDouble(),
          name: [
            ip['city'],
            ip['region'],
            ip['country'],
          ].whereType<String>().toSet().join(', '),
        );
        _at = DateTime.now();
      }
    } catch (_) {}
    return _here;
  }
}
