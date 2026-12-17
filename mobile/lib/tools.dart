import 'dart:math' as math;

import 'dart:convert';

import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;
import 'package:math_expressions/math_expressions.dart';

import 'info_tools.dart';
import 'memory.dart';
import 'phone_tools.dart';
import 'proactive.dart';
import 'settings.dart';

/// A tool the LLM can call — mirrors backend/app/tools/builtin/*.
class Tool {
  Tool(this.name, this.description, this.parameters, this.run);
  final String name;
  final String description;
  final Map<String, dynamic> parameters; // JSON schema
  final Future<String> Function(Map<String, dynamic> args) run;

  Map<String, dynamic> get schema => {
    'type': 'function',
    'function': {
      'name': name,
      'description': description,
      'parameters': parameters,
    },
  };
}

List<Tool> activeTools(Settings s) => [
  if (s.toolCalculator) calculatorTool,
  if (s.toolDatetime) datetimeTool,
  if (s.toolWebSearch) webSearchTool(s),
  if (s.toolInfo) ...infoTools(),
  if (s.toolPhone) ...phoneTools(s),
  if (s.proactive) ...proactiveTools(s),
  if (s.memory) ...memoryTools(),
];

final calculatorTool = Tool(
  'calculator',
  'Evaluate a math expression, e.g. "2*(3+4)^2", "sqrt(144)", "sin(pi/2)".',
  {
    'type': 'object',
    'properties': {
      'expression': {'type': 'string', 'description': 'The math expression'},
    },
    'required': ['expression'],
  },
  (args) async {
    final expr = (args['expression'] ?? '').toString();
    try {
      final exp = GrammarParser().parse(expr.replaceAll('**', '^'));
      final ctx = ContextModel()
        ..bindVariableName('pi', Number(math.pi))
        ..bindVariableName('e', Number(math.e));
      final num r = RealEvaluator(ctx).evaluate(exp);
      final out = r == r.roundToDouble() && r.abs() < 1e15
          ? r.toInt().toString()
          : r.toString();
      return '$expr = $out';
    } catch (e) {
      return 'Could not evaluate "$expr": $e';
    }
  },
);

final datetimeTool = Tool(
  'datetime_tool',
  'Get the current local date, time, weekday and timezone.',
  {'type': 'object', 'properties': {}},
  (args) async {
    final n = DateTime.now();
    const days = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday',
    ];
    String two(int x) => x.toString().padLeft(2, '0');
    final off = n.timeZoneOffset;
    final sign = off.isNegative ? '-' : '+';
    return 'Now: ${days[n.weekday - 1]}, ${n.year}-${two(n.month)}-${two(n.day)} '
        '${two(n.hour)}:${two(n.minute)} (${n.timeZoneName}, UTC$sign'
        '${two(off.inHours.abs())}:${two(off.inMinutes.abs() % 60)})';
  },
);

const _ua =
    'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

class _Hit {
  _Hit(this.title, this.snippet, this.url);
  final String title, snippet, url;
}

String _format(List<_Hit> hits) {
  if (hits.isEmpty) return 'No search results found.';
  final b = StringBuffer('Search results:\n');
  for (var i = 0; i < hits.length; i++) {
    b.writeln(
      '\n${i + 1}. ${hits[i].title}\n   ${hits[i].snippet}\n   URL: ${hits[i].url}',
    );
  }
  return b.toString();
}

Tool webSearchTool(Settings s) => Tool(
  'web_search',
  'Search the web for current or specific information: prices, scores, '
      'events, reviews, how-tos, anything recent or not on Wikipedia.',
  {
    'type': 'object',
    'properties': {
      'query': {'type': 'string', 'description': 'Search query'},
    },
    'required': ['query'],
  },
  (args) async {
    final q = (args['query'] ?? '').toString();
    final n = s.webSearchResults;
    try {
      final hits = switch (s.searchProvider) {
        'brave' => await _brave(q, n, s.keys['search_brave'] ?? ''),
        'tavily' => await _tavily(q, n, s.keys['search_tavily'] ?? ''),
        _ => await _duckduckgo(q, n),
      };
      return _format(hits);
    } catch (e) {
      return 'Unable to perform web search: $e';
    }
  },
);

Future<List<_Hit>> _brave(String q, int n, String key) async {
  if (key.isEmpty) throw Exception('no Brave Search key set in Admin');
  final r = await http
      .get(
        Uri.https('api.search.brave.com', '/res/v1/web/search', {
          'q': q,
          'count': '$n',
        }),
        headers: {'Accept': 'application/json', 'X-Subscription-Token': key},
      )
      .timeout(const Duration(seconds: 12));
  if (r.statusCode != 200) throw Exception('Brave HTTP ${r.statusCode}');
  final res = ((jsonDecode(r.body)['web'] ?? {})['results'] as List?) ?? [];
  return [
    for (final x in res.take(n))
      _Hit(
        '${x['title']}',
        html.parseFragment('${x['description'] ?? ''}').text ?? '',
        '${x['url']}',
      ),
  ];
}

Future<List<_Hit>> _tavily(String q, int n, String key) async {
  if (key.isEmpty) throw Exception('no Tavily key set in Admin');
  final r = await http
      .post(
        Uri.parse('https://api.tavily.com/search'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $key',
        },
        body: jsonEncode({'query': q, 'max_results': n}),
      )
      .timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw Exception('Tavily HTTP ${r.statusCode}');
  final res = (jsonDecode(r.body)['results'] as List?) ?? [];
  return [
    for (final x in res.take(n))
      _Hit('${x['title']}', '${x['content'] ?? ''}', '${x['url']}'),
  ];
}

/// DuckDuckGo's no-JS endpoint — keyless, same source as the desktop ddgs
/// tool, but it bot-checks IPs that search a lot (HTTP 202 "anomaly" page).
Future<List<_Hit>> _duckduckgo(String q, int n) async {
  final r = await http
      .post(
        Uri.parse('https://html.duckduckgo.com/html/'),
        headers: {
          'User-Agent': _ua,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: {'q': q},
      )
      .timeout(const Duration(seconds: 12));
  if (r.statusCode == 202 || r.body.contains('anomaly')) {
    throw Exception(
      'web search is unavailable right now (DuckDuckGo is rate-limiting '
      'this network). Use the wikipedia tool for facts, news for current '
      'events or weather for forecasts instead — or a free Brave/Tavily key '
      'in Admin → Tools makes web_search reliable.',
    );
  }
  final doc = html.parse(r.body);
  final hits = <_Hit>[];
  for (final res in doc.querySelectorAll('.result')) {
    if (res.classes.contains('result--ad')) continue;
    final a = res.querySelector('.result__a');
    if (a == null) continue;
    var href = a.attributes['href'] ?? '';
    final uddg = Uri.tryParse(href.startsWith('//') ? 'https:$href' : href)
        ?.queryParameters['uddg'];
    if (uddg != null) href = uddg;
    hits.add(
      _Hit(
        a.text.trim(),
        res.querySelector('.result__snippet')?.text.trim() ?? '',
        href,
      ),
    );
    if (hits.length >= n) break;
  }
  return hits;
}
