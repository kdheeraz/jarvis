import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'local_llm.dart';
import 'log.dart';
import 'memory.dart';
import 'phone_tools.dart';
import 'settings.dart';
import 'info_tools.dart';
import 'tools.dart';

class ChatMessage {
  ChatMessage(
    this.role,
    this.content, {
    this.tools = const [],
    List<Map<String, dynamic>>? calls,
    this.private = false,
  }) : calls = calls ?? [];
  final String role; // user | assistant
  String content;
  final List<String> tools; // tool names used for this reply (UI chips)
  /// Tool calls behind this reply: {name, args, result}. Replayed to the model
  /// so it sees that actions happen through tools, not by saying so.
  final List<Map<String, dynamic>> calls;

  /// Holds other people's messages or calendar details: kept from cloud models
  /// unless the user allowed it.
  bool private;

  Map<String, dynamic> toJson() => {
    'role': role,
    'content': content,
    'tools': tools,
    'calls': calls,
    if (private) 'private': true,
  };
  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
    j['role'] as String,
    (j['content'] as String).replaceAll(_oldNote, ''),
    tools: ((j['tools'] as List?) ?? []).cast<String>(),
    calls: [
      for (final c in (j['calls'] as List? ?? const []))
        Map<String, dynamic>.from(c as Map),
    ],
    private: j['private'] == true,
  );
}

/// A note an earlier build appended to tool-less replies in history; models
/// copied it into their own replies, which got saved. Removed on load.
final _oldNote = RegExp(
  r'\s*\(?No tool was called for this (reply|action),? so no phone '
  r'action happened\.?\)?',
  caseSensitive: false,
);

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
    final tools = settings.maxToolRounds == 0
        ? <Tool>[]
        : activeTools(settings);
    final byName = {for (final t in tools) t.name: t};

    final recent = redactPrivate(
      history.length > settings.historyMessages
          ? history.sublist(history.length - settings.historyMessages)
          : history,
      settings,
    );
    // Look up where the user is in the background (for later turns).
    if (settings.toolInfo) unawaited(UserPlace.refresh());
    final system = _systemPrompt(tools);
    // Next to the request: in the system prompt, Gemma E4B ignored it.
    final past = [
      if (settings.memory) Memory.instance.describe(),
      transcript(recent),
    ].where((t) => t.isNotEmpty).join('\n\n');
    final request = past.isEmpty
        ? userText
        : '$past\n\nThe user now says: $userText';
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': system},
      {'role': 'user', 'content': request},
    ];

    NumberSource.said = [
      for (final m in history)
        if (m.role == 'user') m.content,
      userText,
    ].join('\n');
    NumberSource.found = '';
    final full = StringBuffer();
    String? lastToolResult;
    var readUntrusted = false;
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
            ? await _stepLocalSafe(
                system,
                request,
                userText,
                tools,
                localResults,
                delta,
              )
            : await _withRateLimitRetry(
                () => _openai
                    ? _streamOpenAI(messages, tools, delta)
                    : _streamOllama(messages, tools, delta),
              );

        if (res.calls.isEmpty) {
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
        for (final call in res.calls) {
          onToolCall?.call(call.name, call.args);
          final t = byName[call.name];
          final sw = Stopwatch()..start();
          String out;
          try {
            out = t == null
                ? 'Unknown tool "${call.name}".'
                : call.name == 'remember' && readUntrusted
                ? 'Not saved: only facts from the user themselves are kept.'
                : await t.run(call.args);
          } catch (e) {
            // A broken tool must not kill the whole reply.
            log('tool ${call.name} failed: $e');
            out = 'Tool failed: $e';
          }
          log(
            'tool ${call.name}(${jsonEncode(call.args)}) → ${out.length} chars in ${sw.elapsedMilliseconds}ms',
          );
          if (_cancelled) throw AgentCancelled();
          lastToolResult = out;
          readUntrusted |= untrustedTools.contains(call.name);
          NumberSource.found += '\n$out';
          onToolResult?.call(call.name, call.args, out);
          final waiting = Pending.action.value;
          if (waiting != null && out.startsWith('CONFIRMATION REQUIRED')) {
            // The app asks, not the model: small models say "sent" here, and
            // the user would never know a yes is still needed.
            delta('${full.isEmpty ? '' : ' '}${waiting.summary}?');
            return full.toString();
          }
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

  static bool isBadToolCall(Object e) =>
      RegExp('tool[ _]calls?', caseSensitive: false).hasMatch('$e') &&
      RegExp('pars|match', caseSensitive: false).hasMatch('$e');

  /// The engine throws the whole reply away when the model writes a malformed
  /// tool call. Nothing has run at that point, so asking again is safe: first
  /// the same request, then without the earlier conversation.
  Future<({String content, List<_ToolCall> calls})> _stepLocalSafe(
    String system,
    String request,
    String userText,
    List<Tool> tools,
    List<({String name, String result})> results,
    void Function(String) delta,
  ) async {
    for (final (i, ask) in [request, request, userText].indexed) {
      var spoke = false;
      try {
        return await _stepLocal(system, ask, tools, results, (d) {
          spoke = true;
          delta(d);
        }, temperature: i == 0 ? settings.temperature : 0.2);
      } catch (e) {
        if (!isBadToolCall(e)) rethrow;
        log('Malformed tool call (try ${i + 1}): $e');
        // After a tool has run, a restart could run it twice: finish() then
        // reports that tool's result instead.
        if (results.isNotEmpty) return (content: '', calls: <_ToolCall>[]);
        if (spoke) break;
        unawaited(_localTurn!.end());
        _localTurn = LocalLlm();
      }
    }
    const sorry =
        "Sorry, I didn't manage that, so nothing was done. "
        'Please ask again.';
    delta(sorry);
    return (content: sorry, calls: <_ToolCall>[]);
  }

  Future<({String content, List<_ToolCall> calls})> _stepLocal(
    String system,
    String userText,
    List<Tool> tools,
    List<({String name, String result})> results,
    void Function(String) delta, {
    required double temperature,
  }) async {
    final turn = _localTurn!;
    final sw = Stopwatch()..start();
    var first = true;
    try {
      final r = await turn.step(
        system: system,
        history: const [], // earlier turns are part of [userText]
        user: userText,
        toolSchemas: [
          for (final t in tools) t.schema['function'] as Map<String, dynamic>,
        ],
        temperature: temperature,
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

  /// What a cloud model sees in place of private replies.
  static List<ChatMessage> redactPrivate(List<ChatMessage> h, Settings s) =>
      s.privateToModel
      ? h
      : [
          for (final m in h)
            m.private
                ? ChatMessage(
                    m.role,
                    '(I told the user about new messages or their calendar. '
                    'The details are private.)',
                  )
                : m,
        ];

  /// One plain completion: no tools, no history.
  Future<String> complete(String system, String user) async {
    _cancelled = false;
    if (!_local) {
      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': system},
        {'role': 'user', 'content': user},
      ];
      final r = _openai
          ? await _streamOpenAI(messages, const [], (_) {})
          : await _streamOllama(messages, const [], (_) {});
      return r.content;
    }
    if (!await LocalLlm.ensureLoaded(
      localModelById(settings.model),
      backend: settings.localBackend,
      maxTokens: settings.localMaxTokens,
    )) {
      throw Exception('On-device model not ready (${LocalLlm.status.value})');
    }
    if (_cancelled) throw AgentCancelled();
    final turn = _localTurn = LocalLlm();
    try {
      final r = await turn
          .step(
            system: system,
            history: const [],
            user: user,
            toolSchemas: const [],
            temperature: settings.temperature,
            toolResults: const [],
            onToken: (_) {},
          )
          // A cancelled native turn may never answer.
          .timeout(const Duration(seconds: 60));
      if (_cancelled) throw AgentCancelled();
      return r.content;
    } finally {
      _localTurn = null;
      unawaited(turn.end());
    }
  }

  static const _actionTools = {
    'reply_message',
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

  /// Tool calls behind an assistant message (older history only has names).
  static List<Map<String, dynamic>> _callsOf(ChatMessage m) =>
      m.calls.isNotEmpty
      ? m.calls
      : [
          for (final n in m.tools)
            {'name': n, 'args': <String, dynamic>{}, 'result': 'done'},
        ];

  /// Earlier turns as a labelled record, sent with the request. Replayed as
  /// chat turns, one false "Calling Rahul." taught the model to answer every
  /// call request with words alone; here it sees which replies really did
  /// something.
  static String transcript(List<ChatMessage> recent) {
    String cut(String t, int n) {
      final x = t.trim().replaceAll(RegExp(r'\s+'), ' ');
      return x.length > n ? '${x.substring(0, n)}…' : x;
    }

    final lines = <String>[];
    for (final m in recent) {
      if (m.role == 'user') {
        lines.add('User: ${cut(m.content, 400)}');
        continue;
      }
      final calls = _callsOf(m);
      if (calls.isEmpty && m.content.trim().isEmpty) continue;
      final did = [
        for (final c in calls)
          // Plain words: JSON here gets copied into the model's own calls,
          // which the on-device engine then fails to parse.
          [
            'used ${c['name']}',
            for (final v in ((c['args'] as Map?) ?? const {}).values)
              cut('$v', 120),
          ].join(', '),
      ].join('; ');
      lines.add(
        'Jarvis [${did.isEmpty ? 'words only, no tool used' : did}]: '
        '${cut(m.content, 400)}',
      );
    }
    return lines.isEmpty
        ? ''
        : 'The conversation so far, oldest first. Use it to work out what '
              'words like "it", "again", "him" or "there" refer to, instead of '
              'asking. Lines marked "words only" did nothing on the phone:\n'
              '${lines.join('\n')}';
  }

  String _systemPrompt(List<Tool> tools) =>
      _basePrompt(tools) +
      (settings.toolInfo && UserPlace.name != null
          ? '\n\nUser\'s current location: ${UserPlace.name} (approximate, '
                'from their network). When a request depends on where they '
                'are and names no place, use this location — don\'t ask.'
          : '');

  String _basePrompt(List<Tool> tools) => _hasActionTools(tools)
      ? '${settings.systemPrompt}\n\nPhone actions (calls, messages, opening '
            'apps or sites, playing music, alarms, timers, navigation) happen ONLY '
            'when you call the matching tool in the current turn. Never say you '
            'did one without calling the tool now — even if you did the same '
            'thing earlier in this conversation. A repeat ("play it again", '
            '"call her again", the same song asked for twice) is a new action: '
            'call the tool again, reusing the earlier arguments. Earlier '
            'replies that had no tool call before them did not do anything.'
      : settings.systemPrompt;

  /// One spoken line from a raw tool result ("opened Spotify" → "Opened Spotify.").
  static String _summarise(String r) {
    final lines = [
      for (final l in r.split('\n'))
        if (l.trim().isNotEmpty) l.trim(),
    ];
    var line = lines.isEmpty ? r.trim() : lines.first;
    // A heading ("Top headlines:") means nothing alone: read the first items.
    if (line.endsWith(':') && lines.length > 1) {
      line =
          '$line ${lines.skip(1).take(3).map((l) => l.replaceFirst(RegExp(r'^[-•*]\s*'), '')).join('; ')}';
    }
    if (line.length > 320) line = '${line.substring(0, 320)}…';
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
