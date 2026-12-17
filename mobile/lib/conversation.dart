import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'agent.dart';
import 'log.dart';
import 'phone_tools.dart';
import 'proactive.dart' show privateTools;
import 'settings.dart';
import 'speech_text.dart';
import 'voice.dart';

/// Owns the message list and runs turns: user text → agent stream → UI + TTS.
class Conversation extends ChangeNotifier {
  Conversation(this.store, this.voice) {
    voice.onUtterance = (t) => send(t, spoken: true);
    voice.onBargeIn = _cancelTurn;
  }

  final SettingsStore store;
  final VoiceEngine voice;
  final List<ChatMessage> messages = [];
  JarvisAgent? _agent;
  bool busy = false;
  String? activeTool;
  String? lastError;
  int _turn = 0;

  Future<File> get _file async =>
      File('${(await getApplicationDocumentsDirectory()).path}/history.json');

  Future<void> load() async {
    try {
      final f = await _file;
      if (f.existsSync()) {
        final list = jsonDecode(await f.readAsString()) as List;
        messages.addAll(
          list.map((e) => ChatMessage.fromJson(e as Map<String, dynamic>)),
        );
      }
    } catch (e) {
      log('History load failed: $e');
    }
    notifyListeners();
  }

  Future<void> _save() async {
    final f = await _file;
    await f.writeAsString(jsonEncode(messages.map((m) => m.toJson()).toList()));
  }

  Future<void> clear() async {
    _cancelTurn();
    messages.clear();
    await _save();
    notifyListeners();
  }

  String exportText() => messages
      .map((m) => '${m.role == 'user' ? 'You' : 'Jarvis'}: ${m.content}')
      .join('\n\n');

  void _cancelTurn() {
    _turn++;
    _agent?.cancel();
    voice.interrupt();
    if (busy) {
      busy = false;
      activeTool = null;
      if (messages.isNotEmpty &&
          messages.last.role == 'assistant' &&
          messages.last.content.isNotEmpty) {
        messages.last.content += ' …';
      }
      _save();
      notifyListeners();
    }
  }

  void stop() {
    Pending.action.value = null;
    _cancelTurn();
  }

  /// Confirm / cancel from the on-screen buttons.
  Future<void> confirmPending({required bool yes}) async {
    final p = Pending.action.value;
    if (p == null) return;
    Pending.action.value = null;
    await _localTurn(
      yes ? 'Yes' : 'Cancel',
      yes ? await p.run() : 'Okay, cancelled.',
      did: yes ? p.summary : null,
      spoken: voice.state.value != VoiceState.off || store.s.speakReplies,
    );
  }

  /// A turn answered by the app itself (no LLM round trip).
  Future<void> _localTurn(
    String userText,
    String replyText, {
    required bool spoken,
    String? did, // the confirmed action, for the model's record
  }) async {
    messages.add(ChatMessage('user', userText));
    messages.add(
      ChatMessage(
        'assistant',
        replyText,
        calls: [
          if (did != null)
            {
              'name': 'the confirmed action',
              'args': {'action': did},
              'result': replyText,
            },
        ],
      ),
    );
    notifyListeners();
    if (spoken) {
      voice.beginReply();
      voice.speak(replyText);
      voice.endReply();
    }
    await _save();
  }

  /// Runs before every user turn (background model work must stop).
  void Function()? beforeTurn;

  /// Jarvis speaks first. Returns once he has finished talking.
  Future<void> announce(String text) async {
    messages.add(ChatMessage('assistant', text, private: true));
    notifyListeners();
    final chunker = SentenceChunker();
    final parts = [...chunker.add(text), ?chunker.flush()];
    voice.beginReply();
    for (final p in parts) {
      final say = stripMarkdownForSpeech(p);
      if (say.isNotEmpty) voice.speak(say);
    }
    voice.endReply();
    await _save();
    final giveUp = DateTime.now().add(const Duration(minutes: 2));
    while (!await voice.quiet() && DateTime.now().isBefore(giveUp)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> send(String text, {bool spoken = false}) async {
    text = text.trim();
    if (text.isEmpty) return;
    beforeTurn?.call();
    if (busy) _cancelTurn();
    final s = store.s;

    // A call/SMS is waiting for the user's go-ahead: the app decides, not the LLM.
    final pending = Pending.action.value;
    if (pending != null) {
      Pending.action.value = null;
      if (Pending.isYes(text)) {
        await _localTurn(
          text,
          await pending.run(),
          spoken: spoken,
          did: pending.summary,
        );
        return;
      }
      if (Pending.isNo(text)) {
        await _localTurn(text, 'Okay, cancelled.', spoken: spoken);
        return;
      }
      log('Pending action dropped: "${pending.summary}"');
      // Anything else: treat as a new request.
    }
    if (s.apiKey.isEmpty && s.needsKey) {
      lastError = 'No ${s.spec.label} API key — open Admin and add it.';
      notifyListeners();
      return;
    }

    final turn = ++_turn;
    final history = List<ChatMessage>.from(messages);
    messages.add(ChatMessage('user', text));
    final tools = <String>[];
    final reply = ChatMessage('assistant', '', tools: tools);
    messages.add(reply);
    busy = true;
    lastError = null;
    notifyListeners();

    final speak = spoken || s.speakReplies;
    final chunker = SentenceChunker();
    if (speak) voice.beginReply();
    final agent = _agent = JarvisAgent(s);
    try {
      await agent.reply(
        history,
        text,
        onToken: (d) {
          if (turn != _turn) return;
          activeTool = null;
          reply.content += d;
          if (speak) {
            for (final piece in chunker.add(d)) {
              final say = stripMarkdownForSpeech(piece);
              if (say.isNotEmpty) voice.speak(say);
            }
          }
          notifyListeners();
        },
        onToolCall: (name, args) {
          if (turn != _turn) return;
          tools.add(name);
          if (privateTools.contains(name)) reply.private = true;
          activeTool = name;
          notifyListeners();
        },
        onToolResult: (name, args, result) {
          if (turn != _turn) return;
          reply.calls.add({
            'name': name,
            'args': args,
            'result': result.length > 300
                ? '${result.substring(0, 300)}…'
                : result,
          });
        },
      );
      if (turn != _turn) return;
      if (speak) {
        final rest = chunker.flush();
        if (rest != null) {
          final say = stripMarkdownForSpeech(rest);
          if (say.isNotEmpty) voice.speak(say);
        }
        voice.endReply();
      }
    } on AgentCancelled {
      return;
    } catch (e) {
      if (turn != _turn) return;
      log('Agent error: $e');
      lastError = '$e';
      if (reply.content.isEmpty) messages.remove(reply);
      voice.interrupt();
    } finally {
      if (turn == _turn) {
        busy = false;
        activeTool = null;
        await _save();
        notifyListeners();
      }
    }
  }
}
