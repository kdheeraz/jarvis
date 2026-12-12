import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'local_llm.dart';
import 'log.dart';
import 'phone_tools.dart';
import 'settings.dart';
import 'tools.dart';

class ChatMessage {
  ChatMessage(
    this.role,
    this.content, {
    this.tools = const [],
    List<Map<String, dynamic>>? calls,
  }) : calls = calls ?? [];
  final String role; // user | assistant
  String content;
  final List<String> tools; // tool names used for this reply (UI chips)
  /// Tool calls behind this reply: {name, args, result}. Replayed to the model
  /// so it sees that actions happen through tools, not by saying so.
  final List<Map<String, dynamic>> calls;

  Map<String, dynamic> toJson() => {
    'role': role,
    'content': content,
    'tools': tools,
    'calls': calls,
  };
  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
    j['role'] as String,
    j['content'] as String,
    tools: ((j['tools'] as List?) ?? []).cast<String>(),
    calls: [
      for (final c in (j['calls'] as List? ?? const []))
        Map<String, dynamic>.from(c as Map),
    ],
  );
}

class AgentCancelled implements Exception {}

class _ToolCall {
  _ToolCall(this.id, this.name, this.args);
  final String id;
  final String name;
  final Map<String, dynamic> args;
}

/// Streaming chat client with a ReAct-style tool loop — the on-device
/// equivalent of backend/app/llm/agent.py. Speaks Ollama's native /api/chat
/// or the OpenAI /chat/completions format (Groq, Gemini, Sarvam, xAI, …).
class JarvisAgent {
  JarvisAgent(this.settings);
  final Settings settings;
  http.Client? _client;
  bool _cancelled = false;

  ProviderSpec get _spec => settings.spec;
  bool get _openai => _spec.kind == ApiKind.openai;
  bool get _local => _spec.kind == ApiKind.local;
  LocalLlm? _localTurn;

  void cancel() {
    _cancelled = true;
    _client?.close();
    _localTurn?.cancel();
  }

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    if (settings.apiKey.isNotEmpty) ...{
      'Authorization': 'Bearer ${settings.apiKey}',
      if (_spec.id == 'sarvam') 'api-subscription-key': settings.apiKey,
    },
  };

  String get _base => settings.baseUrl.replaceAll(RegExp(r'/+$'), '');

  /// Streams one reply. [onToken] receives content deltas; returns full text.
  Future<String> reply(
    List<ChatMessage> history,
    String userText, {
    required void Function(String delta) onToken,
    void Function(String name, Map<String, dynamic> args)? onToolCall,
    void Function(String name, Map<String, dynamic> args, String result)?
    onToolResult,
  }) async {
    _cancelled = false;
    PhoneContext.userText = userText;
    final tools = settings.maxToolRounds == 0
        ? <Tool>[]
        : activeTools(settings);
    final byName = {for (final t in tools) t.name: t};

    var recent = _sanitize(
      history.length > settings.historyMessages
          ? history.sublist(history.length - settings.historyMessages)
          : history,
    );
    final system = _systemPrompt(tools);
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': system},
      ..._replay(recent),
      {'role': 'user', 'content': userText},
    ];

    final full = StringBuffer();
    String? lastToolResult;
    void delta(String d) {
      full.write(d);
      onToken(d);
    }

    /// Small models often run a tool and then return no text at all, which
    /// would leave Jarvis silent. Fall back to a short spoken summary.
    String finish() {
      if (full.toString().trim().isEmpty && lastToolResult != null) {
        log('Model returned no text after a tool; using tool result');
        final r = lastToolResult.trim();
        delta(
          r.startsWith('CONFIRMATION REQUIRED')
              ? (Pending.action.value != null
                    ? '${Pending.action.value!.summary}?'
                    : 'Shall I go ahead?')
              : _summarise(r),
        );
      }
      return full.toString();
    }

    // On-device: one stateful LiteRT-LM conversation per reply; tool results
    // are fed back into it instead of resending the whole message list.
    final localResults = <({String name, String result})>[];
    var usedTool = false, retried = false;
    // After a retry, the model's text is not shown/spoken (already said).
    void out(String d) {
      if (!retried) delta(d);
    }

    if (_local) {
      final m = localModelById(settings.model);
      if (!await LocalLlm.ensureLoaded(
        m,
        backend: settings.localBackend,
        maxTokens: settings.localMaxTokens,
      )) {
        throw Exception(
          'On-device model not ready (${LocalLlm.status.value}). '
          'Open Admin → LLM provider to download it.',
        );
      }
      if (_cancelled) throw AgentCancelled();
      _localTurn = LocalLlm();
    }
    try {
      for (var round = 0; round <= settings.maxToolRounds; round++) {
        final lastRound = round == settings.maxToolRounds;
        if (lastRound && round > 0 && !_local) {
          // Keep the tools attached (providers like Groq reject a tool call
          // when no tools were sent) but tell the model to answer now.
          messages.add({
            'role': 'user',
            'content':
                '(Tool budget reached. Answer the user now using the '
                'information above. Do not call any more tools.)',
          });
        }
        final res = _local
            ? await _stepLocal(
                recent,
                system,
                userText,
                tools,
                localResults,
                out,
              )
            : await _withRateLimitRetry(
                () => _openai
                    ? _streamOpenAI(messages, tools, out)
                    : _streamOllama(messages, tools, out),
              );

        if (res.calls.isEmpty) {
          // Small models copy earlier replies ("Playing X on YouTube") without
          // calling the tool, so nothing happens. Retry once with no history
          // (where they call tools reliably); the retry's text stays silent
          // because the claim was already spoken.
          if (!usedTool &&
              !retried &&
              _hasActionTools(tools) &&
              _claimsAction(full.toString()) &&
              round < settings.maxToolRounds) {
            retried = true;
            log(
              'Reply claims an action but no tool was called — retrying '
              'without history',
            );
            recent = const [];
            if (_local) {
              unawaited(_localTurn!.end());
              _localTurn = LocalLlm();
              localResults.clear();
            } else {
              messages
                ..clear()
                ..add({'role': 'system', 'content': system})
                ..add({'role': 'user', 'content': userText});
            }
            continue;
          }
          if (retried && !usedTool) {
            log('Model still did not call a tool after the retry');
            delta(
              " Sorry — that didn't actually go through. Please ask again.",
            );
          }
          return finish();
        }
        if (lastRound) {
          log('Ignoring tool calls after budget of ${settings.maxToolRounds}');
          if (full.isEmpty) {
            const msg = "Sorry, I couldn't find a good answer to that.";
            delta(msg);
          }
          return full.toString();
        }

        if (!_local) messages.add(_assistantToolMsg(res.content, res.calls));
        localResults.clear();
        usedTool = true;
        for (final call in res.calls) {
          onToolCall?.call(call.name, call.args);
          final t = byName[call.name];
          final sw = Stopwatch()..start();
          final out = t == null
              ? 'Unknown tool "${call.name}".'
              : await t.run(call.args);
          log(
            'tool ${call.name}(${jsonEncode(call.args)}) → ${out.length} chars in ${sw.elapsedMilliseconds}ms',
          );
          if (_cancelled) throw AgentCancelled();
          lastToolResult = out;
          onToolResult?.call(call.name, call.args, out);
          if (_local) {
            localResults.add((name: call.name, result: out));
            continue;
          }
          messages.add(
            _openai
                ? {'role': 'tool', 'tool_call_id': call.id, 'content': out}
                : {'role': 'tool', 'tool_name': call.name, 'content': out},
          );
        }
      }
      return finish();
    } finally {
      final t = _localTurn;
      _localTurn = null;
      if (t != null) unawaited(t.end());
    }
  }

  Future<({String content, List<_ToolCall> calls})> _stepLocal(
    List<ChatMessage> recent,
    String system,
    String userText,
    List<Tool> tools,
    List<({String name, String result})> results,
    void Function(String) delta,
  ) async {
    final turn = _localTurn!;
    final sw = Stopwatch()..start();
    var first = true;
    try {
      final r = await turn.step(
        system: system,
        history: [
          for (final m in recent)
            if (m.content.trim().isNotEmpty || _callsOf(m).isNotEmpty)
              {
                'role': m.role == 'user' ? 'user' : 'model',
                'text': m.content,
                'calls': [
                  if (m.role == 'assistant')
                    for (final c in _callsOf(m))
                      {
                        'name': c['name'],
                        'args': jsonEncode(c['args'] ?? const {}),
                        'result': '${c['result'] ?? 'done'}',
                      },
                ],
              },
        ],
        user: userText,
        toolSchemas: [
          for (final t in tools) t.schema['function'] as Map<String, dynamic>,
        ],
        temperature: settings.temperature,
        toolResults: List.of(results),

        onToken: (t) {
          if (first) {
            first = false;
            log('Local LLM first token ${sw.elapsedMilliseconds}ms');
          }
          delta(t);
        },
      );
      if (r.calls.isNotEmpty) {
        log('Local LLM tool call after ${sw.elapsedMilliseconds}ms');
      }
      return (
        content: r.content,
        calls: [
          for (var i = 0; i < r.calls.length; i++)
            _ToolCall('local_$i', r.calls[i].name, r.calls[i].args),
        ],
      );
    } catch (e) {
      if (_cancelled) throw AgentCancelled();
      rethrow;
    }
  }

  static const _actionTools = {
    'call_contact',
    'send_sms',
    'whatsapp_message',
    'open_app',
    'open_in_chrome',
    'navigate',
    'set_alarm',
    'set_timer',
    'add_calendar_event',
    'play_media',
  };
  static bool _hasActionTools(List<Tool> tools) =>
      tools.any((t) => _actionTools.contains(t.name));

  static final _claimRe = RegExp(
    r"\b(playing|now playing|started|starting|opened|opening|launch(ed|ing)|"
    r"calling|dialing|dialling|navigating|sent|sending|"
    r"alarm (is |has been )?set|set (an |the |your )?alarm|"
    r"timer (is |has been )?set|set (a |the |your )?timer|added (it |that )?to your calendar)\b",
    caseSensitive: false,
  );
  static bool _claimsAction(String text) => _claimRe.hasMatch(text);

  /// Tool calls behind an assistant message (older history only has names).
  static List<Map<String, dynamic>> _callsOf(ChatMessage m) =>
      m.calls.isNotEmpty
      ? m.calls
      : [
          for (final n in m.tools)
            {'name': n, 'args': <String, dynamic>{}, 'result': 'done'},
        ];

  /// Drop old replies that claimed an action with no tool behind them (and
  /// the request they answered) — the model would copy them.
  static List<ChatMessage> _sanitize(List<ChatMessage> h) {
    final out = <ChatMessage>[];
    for (final m in h) {
      if (m.role == 'assistant' &&
          _callsOf(m).isEmpty &&
          _claimsAction(m.content)) {
        if (out.isNotEmpty && out.last.role == 'user') out.removeLast();
        continue;
      }
      out.add(m);
    }
    return out;
  }

  /// History as API messages, each past tool call replayed as a real
  /// assistant tool_call + tool result before the reply text.
  List<Map<String, dynamic>> _replay(List<ChatMessage> recent) {
    final out = <Map<String, dynamic>>[];
    var n = 0;
    for (final m in recent) {
      final calls = m.role == 'assistant'
          ? _callsOf(m)
          : const <Map<String, dynamic>>[];
      if (calls.isNotEmpty) {
        final tc = [
          for (final c in calls)
            _ToolCall(
              'h${n++}',
              c['name'] as String,
              Map<String, dynamic>.from((c['args'] as Map?) ?? const {}),
            ),
        ];
        out.add(_assistantToolMsg('', tc));
        for (var i = 0; i < tc.length; i++) {
          final r = '${calls[i]['result'] ?? 'done'}';
          out.add(
            _openai
                ? {'role': 'tool', 'tool_call_id': tc[i].id, 'content': r}
                : {'role': 'tool', 'tool_name': tc[i].name, 'content': r},
          );
        }
      }
      if (m.content.trim().isNotEmpty) {
        out.add({'role': m.role, 'content': m.content});
      }
    }
    return out;
  }

  String _systemPrompt(List<Tool> tools) => _hasActionTools(tools)
      ? '${settings.systemPrompt}\n\nPhone actions (calls, messages, opening '
            'apps or sites, playing music, alarms, timers, navigation) happen ONLY '
            'when you call the matching tool in the current turn. Never say you '
            'did one without calling the tool now — even if you did the same '
            'thing earlier in this conversation.'
      : settings.systemPrompt;

  /// One spoken line from a raw tool result ("opened Spotify" → "Opened Spotify.").
  static String _summarise(String r) {
    var line = r
        .split('\n')
        .firstWhere((l) => l.trim().isNotEmpty, orElse: () => r)
        .trim();
    if (line.length > 160) line = '${line.substring(0, 160)}…';
    line = line[0].toUpperCase() + line.substring(1);
    return RegExp(r'[.!?…]$').hasMatch(line) ? line : '$line.';
  }

  /// Free tiers (e.g. Groq: 8k tokens/min) answer 429 with "try again in
  /// 2.6s". Wait that long (up to 15 s) and retry once instead of failing.
  Future<T> _withRateLimitRetry<T>(Future<T> Function() f) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await f();
      } catch (e) {
        final m = RegExp(
          r'HTTP 429.*?try again in ([\d.]+)(ms|s)',
          dotAll: true,
        ).firstMatch('$e');
        if (m == null || _cancelled || attempt >= 2) rethrow;
        var secs = double.parse(m.group(1)!);
        if (m.group(2) == 'ms') secs /= 1000;
        if (secs > 15) rethrow;
        log('Rate limited — retrying in ${secs.toStringAsFixed(1)}s');
        await Future.delayed(
          Duration(milliseconds: (secs * 1000).ceil() + 500 * (attempt + 1)),
        );
        if (_cancelled) throw AgentCancelled();
      }
    }
  }

  Map<String, dynamic> _assistantToolMsg(
    String content,
    List<_ToolCall> calls,
  ) => _openai
      ? {
          'role': 'assistant',
          'content': content.isEmpty ? null : content,
          'tool_calls': [
            for (final c in calls)
              {
                'id': c.id,
                'type': 'function',
                'function': {'name': c.name, 'arguments': jsonEncode(c.args)},
              },
          ],
        }
      : {
          'role': 'assistant',
          'content': content,
          'tool_calls': [
            for (final c in calls)
              {
                'function': {'name': c.name, 'arguments': c.args},
              },
          ],
        };

  static Map<String, dynamic> _parseArgs(dynamic a) {
    if (a is Map) return a.cast<String, dynamic>();
    if (a is String && a.trim().isNotEmpty) {
      try {
        final d = jsonDecode(a);
        if (d is Map) return d.cast<String, dynamic>();
      } catch (_) {}
    }
    return {};
  }

  /// Opens a streaming POST and yields response lines; maps errors.
  Stream<String> _lines(String path, Map<String, dynamic> body) async* {
    final req = http.Request('POST', Uri.parse('$_base$path'))
      ..headers.addAll(_headers)
      ..body = jsonEncode(body);
    _client = http.Client();
    try {
      final resp = await _client!
          .send(req)
          .timeout(Duration(seconds: settings.requestTimeoutSec));
      if (resp.statusCode != 200) {
        final err = await resp.stream.bytesToString();
        throw Exception(
          '${_spec.label} HTTP ${resp.statusCode}: ${_short(err)}',
        );
      }
      yield* resp.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());
    } on http.ClientException {
      if (_cancelled) throw AgentCancelled();
      rethrow;
    } finally {
      _client?.close();
      _client = null;
    }
  }

  // ------------------------------------------------------------- Ollama native

  Future<({String content, List<_ToolCall> calls})> _streamOllama(
    List<Map<String, dynamic>> messages,
    List<Tool> tools,
    void Function(String) onDelta,
  ) async {
    final body = {
      'model': settings.model,
      'messages': messages,
      'stream': true,
      'think': settings.think,
      'options': {'temperature': settings.temperature},
      if (tools.isNotEmpty) 'tools': [for (final t in tools) t.schema],
    };
    final sw = Stopwatch()..start();
    var first = true;
    final content = StringBuffer();
    final calls = <_ToolCall>[];
    await for (final line in _lines('/api/chat', body)) {
      if (_cancelled) throw AgentCancelled();
      if (line.trim().isEmpty) continue;
      final j = jsonDecode(line) as Map<String, dynamic>;
      if (j['error'] != null) throw Exception('Ollama: ${j['error']}');
      final msg = j['message'] as Map<String, dynamic>?;
      if (msg != null) {
        final c = msg['content'] as String? ?? '';
        if (c.isNotEmpty) {
          if (first) {
            log('LLM first token ${sw.elapsedMilliseconds}ms');
            first = false;
          }
          content.write(c);
          onDelta(c);
        }
        for (final tc in (msg['tool_calls'] as List?) ?? const []) {
          final fn = (tc as Map)['function'] as Map;
          calls.add(
            _ToolCall(
              'call_${calls.length}',
              fn['name'] as String,
              _parseArgs(fn['arguments']),
            ),
          );
          log('LLM tool call after ${sw.elapsedMilliseconds}ms');
        }
      }
      if (j['done'] == true) break;
    }
    return (content: content.toString(), calls: calls);
  }

  // --------------------------------------------------------- OpenAI-compatible

  Future<({String content, List<_ToolCall> calls})> _streamOpenAI(
    List<Map<String, dynamic>> messages,
    List<Tool> tools,
    void Function(String) onDelta,
  ) async {
    final body = <String, dynamic>{
      'model': settings.model,
      'messages': messages,
      'stream': true,
      'temperature': settings.temperature,
      if (tools.isNotEmpty) 'tools': [for (final t in tools) t.schema],
      if (tools.isNotEmpty) 'tool_choice': 'auto',
      // Sarvam reasons by default and reasoning can eat the whole token budget.
      if (_spec.id == 'sarvam') ...{
        'reasoning_effort': settings.think ? 'medium' : 'none',
        'max_tokens': 4096,
      },
    };
    final sw = Stopwatch()..start();
    var first = true;
    final content = StringBuffer();
    // Tool calls arrive as fragments keyed by index; arguments are streamed
    // as partial JSON strings.
    final ids = <int, String>{}, names = <int, String>{};
    final args = <int, StringBuffer>{};
    await for (final line in _lines('/chat/completions', body)) {
      if (_cancelled) throw AgentCancelled();
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data == '[DONE]') break;
      if (data.isEmpty) continue;
      final j = jsonDecode(data) as Map<String, dynamic>;
      if (j['error'] != null) throw Exception('${_spec.label}: ${j['error']}');
      final choices = j['choices'] as List?;
      if (choices == null || choices.isEmpty) continue;
      final d = (choices.first as Map)['delta'] as Map? ?? const {};
      final c = d['content'];
      if (c is String && c.isNotEmpty) {
        if (first) {
          log('LLM first token ${sw.elapsedMilliseconds}ms');
          first = false;
        }
        content.write(c);
        onDelta(c);
      }
      final tcs = d['tool_calls'] as List?;
      if (tcs != null) {
        for (var k = 0; k < tcs.length; k++) {
          final tc = tcs[k] as Map;
          final i = (tc['index'] as num?)?.toInt() ?? (ids.length + k);
          if (tc['id'] != null) ids[i] = tc['id'] as String;
          final fn = tc['function'] as Map?;
          if (fn?['name'] != null) names[i] = fn!['name'] as String;
          final a = fn?['arguments'];
          if (a != null) {
            args
                .putIfAbsent(i, StringBuffer.new)
                .write(a is String ? a : jsonEncode(a));
          }
        }
      }
    }
    final calls = <_ToolCall>[
      for (final i in (names.keys.toList()..sort()))
        _ToolCall(
          ids[i] ?? 'call_$i',
          names[i]!,
          _parseArgs(args[i]?.toString()),
        ),
    ];
    if (calls.isNotEmpty) {
      log('LLM tool call after ${sw.elapsedMilliseconds}ms');
    }
    return (content: content.toString(), calls: calls);
  }

  // -------------------------------------------------------------------- admin

  /// List models available to this key.
  Future<List<String>> listModels() async {
    if (_local) return [for (final m in localModels) m.id];
    final path = _openai ? '/models' : '/api/tags';
    final r = await http
        .get(Uri.parse('$_base$path'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) {
      throw Exception('HTTP ${r.statusCode}: ${_short(r.body)}');
    }
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final List list = _openai ? j['data'] as List : j['models'] as List;
    final models = <String>[
      for (final m in list.cast<Map>())
        if (m['supports_tools'] != false) // Sarvam flags non-tool models
          (m['id'] ?? m['name'] ?? m['model']).toString().replaceFirst(
            'models/',
            '',
          ), // Gemini prefixes ids
    ]..sort();
    return models;
  }

  /// One-shot round trip, returns a human-readable report.
  Future<String> testConnection() async {
    final sw = Stopwatch()..start();
    final used = <String>[];
    final text = await reply(
      [],
      'What time is it? Answer in one short sentence.',
      onToken: (_) {},
      onToolCall: (n, _) => used.add(n),
    );
    return '${_spec.label} · ${settings.model}: OK in ${sw.elapsedMilliseconds}ms'
        '${used.isEmpty ? ' (no tool call)' : ' — tools: ${used.join(', ')}'}\n'
        '“${text.trim()}”';
  }

  static String _short(String s) =>
      s.length > 300 ? '${s.substring(0, 300)}…' : s;
}
