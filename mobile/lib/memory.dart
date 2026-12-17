import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'log.dart';
import 'tools.dart';

/// A short list of facts about the user, kept in a private file on the phone.
/// Small enough to go with every request, so there is nothing to search.
class Memory extends ChangeNotifier {
  Memory([this._file]);
  static final instance = Memory();

  static const maxFacts = 30;
  static const maxLength = 150;

  File? _file;
  final facts = <String>[];

  Future<void> load() async {
    try {
      final f = _file ??= File(
        '${(await getApplicationDocumentsDirectory()).path}/memory.json',
      );
      if (!f.existsSync()) return;
      facts
        ..clear()
        ..addAll((jsonDecode(await f.readAsString()) as List).cast<String>());
      notifyListeners();
    } catch (e) {
      log('Memory load failed: $e');
    }
  }

  Future<void> _save() async {
    notifyListeners();
    final f = _file;
    if (f == null) return;
    // Write beside it first, so a crash can't leave half a file.
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(facts), flush: true);
    await tmp.rename(f.path);
  }

  /// Saves [fact], in place of number [replaces] (1-based) when given.
  Future<String> remember(String fact, {int? replaces}) async {
    final t = fact.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (t.isEmpty) return 'Nothing to remember was given.';
    if (t.length > maxLength) {
      return 'Too long: at most $maxLength characters, one fact at a time.';
    }
    if (facts.any((f) => f.toLowerCase() == t.toLowerCase())) {
      return 'Already remembered: $t';
    }
    if (replaces != null && replaces >= 1 && replaces <= facts.length) {
      facts[replaces - 1] = t;
    } else if (facts.length >= maxFacts) {
      return 'Memory is full ($maxFacts facts), so this was not saved. Ask the '
          'user which one to forget.';
    } else {
      facts.add(t);
    }
    await _save();
    return 'I will remember that, sir.';
  }

  Future<String> forget(int number) async {
    if (number < 1 || number > facts.length) return 'There is no such fact.';
    final gone = facts.removeAt(number - 1);
    await _save();
    return 'Forgotten: $gone';
  }

  Future<void> clear() async {
    facts.clear();
    await _save();
  }

  /// For the prompt; empty when nothing is known.
  String describe() => facts.isEmpty
      ? ''
      : 'What you remember about the user (they told you this; use it when it '
            'helps, e.g. to know who "my wife" is):\n'
            '${[for (var i = 0; i < facts.length; i++) '${i + 1}. ${facts[i]}'].join('\n')}';
}

/// Text from other people or the web must not be able to write to memory.
const untrustedTools = {'missed_messages', 'web_search', 'news', 'wikipedia'};

List<Tool> memoryTools() => [
  Tool(
    'remember',
    'Save a lasting fact the user tells you about themselves: names of family '
        'and friends, likes, habits, plans, how they want you to behave. Use '
        'it when they say "remember…" and also when they mention such a fact '
        'in passing. Not for one-off requests or things you looked up.',
    {
      'type': 'object',
      'properties': {
        'fact': {
          'type': 'string',
          'description':
              'One short sentence, e.g. "The user\'s wife is called Priya."',
        },
        'replaces': {
          'type': 'integer',
          'description':
              'Number of the remembered fact this corrects. Leave out if new.',
        },
      },
      'required': ['fact'],
    },
    (a) => Memory.instance.remember(
      '${a['fact'] ?? ''}',
      replaces: (a['replaces'] as num?)?.toInt(),
    ),
  ),
  if (Memory.instance.facts.isNotEmpty)
    Tool(
      'forget',
      'Delete one remembered fact when the user asks you to forget it.',
      {
        'type': 'object',
        'properties': {
          'number': {
            'type': 'integer',
            'description': 'Its number in the list of remembered facts',
          },
        },
        'required': ['number'],
      },
      (a) => Memory.instance.forget((a['number'] as num?)?.toInt() ?? 0),
    ),
];
