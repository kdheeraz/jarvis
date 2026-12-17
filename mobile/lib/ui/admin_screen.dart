import 'dart:convert';

// One theme system: flutter_markdown_plus reads Theme from flutter/material,
// so the app must use it too (material_ui's Theme is invisible to it — that
// is what made replies render black).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../agent.dart';
import '../conversation.dart';
import '../local_llm.dart';
import '../log.dart';
import '../main.dart' show jarvisCyan;
import '../model_files.dart';
import '../memory.dart';
import '../proactive.dart';
import '../settings.dart';
import '../voice.dart';

import 'package:permission_handler/permission_handler.dart';

import '../wake_word.dart';

/// Admin: keys, model, prompt, tools, voice tuning, and maintenance actions.
/// Edits a copy of the settings; nothing applies until "Save".
class AdminScreen extends StatefulWidget {
  const AdminScreen({
    super.key,
    required this.store,
    required this.voice,
    required this.convo,
  });
  final SettingsStore store;
  final VoiceEngine voice;
  final Conversation convo;

  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> {
  late Settings s;
  bool _dirty = false;
  bool _unlocked = false;
  bool _showKey = false;
  String? _testResult;
  bool _testing = false;

  late final _baseUrl = TextEditingController(text: s.baseUrl);
  late final _apiKey = TextEditingController(text: s.apiKey);
  late final _model = TextEditingController(text: s.model);
  late final _prompt = TextEditingController(text: s.systemPrompt);
  late final _braveKey = TextEditingController(
    text: s.keys['search_brave'] ?? '',
  );
  late final _tavilyKey = TextEditingController(
    text: s.keys['search_tavily'] ?? '',
  );

  @override
  void initState() {
    super.initState();
    s = _clone(widget.store.s);
    _unlocked = s.adminPin.isEmpty;
  }

  static Settings _clone(Settings src) => Settings()
    ..applyJson(src.toJson())
    ..keys = Map.of(src.keys)
    ..adminPin = src.adminPin;

  void _set(VoidCallback f) => setState(() {
    f();
    _dirty = true;
  });

  void _syncText() {
    s.baseUrl = _baseUrl.text.trim();
    s.apiKey = _apiKey.text.trim();
    s.model = _model.text.trim();
    s.systemPrompt = _prompt.text;
    s.keys['search_brave'] = _braveKey.text.trim();
    s.keys['search_tavily'] = _tavilyKey.text.trim();
  }

  /// Switch the active provider: stash the visible fields into the old
  /// provider's slots, then show the new provider's URL / key / model.
  void _switchProvider(String id) {
    _syncText();
    _set(() {
      s.provider = id;
      _baseUrl.text = s.baseUrl;
      _apiKey.text = s.apiKey;
      _model.text = s.model;
      _testResult = null;
    });
  }

  Future<void> _save() async {
    _syncText();
    final old = widget.store.s;
    final voiceChanged = [
      old.ttsLengthScale != s.ttsLengthScale,
      old.ttsNoiseScale != s.ttsNoiseScale,
      old.ttsNoiseW != s.ttsNoiseW,
      old.ttsThreads != s.ttsThreads,
      old.sttThreads != s.sttThreads,
      old.sttEngine != s.sttEngine,
      old.sttOnDevice != s.sttOnDevice,
      old.listenMode != s.listenMode,
      old.vadThreshold != s.vadThreshold,
      old.vadMinSilence != s.vadMinSilence,
      old.vadMinSpeech != s.vadMinSpeech,
      old.vadMaxSpeech != s.vadMaxSpeech,
      old.speakerphone != s.speakerphone,
      old.echoCancel != s.echoCancel,
    ].any((x) => x);
    widget.store.s = _clone(s);
    await widget.store.save();
    if (voiceChanged) {
      await widget.voice.applySettings(widget.store.s);
    } else {
      widget.voice.settings = widget.store.s;
    }
    s.keepScreenOn ? WakelockPlus.enable() : WakelockPlus.disable();
    WakeWord.current?.sync();
    setState(() => _dirty = false);
    _toast('Saved${voiceChanged ? ' — voice engine reloaded' : ''}');
  }

  void _toast(String m) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  // ------------------------------------------------------------------ actions

  JarvisAgent _tempAgent() {
    _syncText();
    return JarvisAgent(_clone(s));
  }

  Future<void> _testConnection() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final r = await _tempAgent().testConnection();
      setState(() => _testResult = '✅ $r');
    } catch (e) {
      setState(() => _testResult = '❌ $e');
    } finally {
      setState(() => _testing = false);
    }
  }

  Future<void> _pickModel() async {
    try {
      final models = await _tempAgent().listModels();
      if (!mounted) return;
      final picked = await showDialog<String>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text('${models.length} models'),
          children: [
            for (final m in models)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(ctx, m),
                child: Text(
                  m,
                  style: TextStyle(color: m == _model.text ? jarvisCyan : null),
                ),
              ),
          ],
        ),
      );
      if (picked != null) _set(() => _model.text = picked);
    } catch (e) {
      _toast('Could not list models: $e');
    }
  }

  Future<void> _testVoice() async {
    if (_dirty) {
      _toast('Save first to hear the new voice settings');
    }
    widget.voice.interrupt();
    widget.voice.beginReply();
    widget.voice.speak(
      'Good evening, sir. All systems are online and ready for your instructions.',
    );
    widget.voice.endReply();
  }

  Future<bool> _confirm(String title, String body) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('OK'),
            ),
          ],
        ),
      ) ??
      false;

  Future<String?> _prompt1(
    String title, {
    String initial = '',
    bool obscure = false,
    int lines = 1,
    TextInputType? kb,
  }) {
    final c = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: c,
          obscureText: obscure,
          maxLines: obscure ? 1 : lines,
          keyboardType: kb,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, c.text),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _setPin() async {
    final p = await _prompt1(
      'New admin PIN (empty = no PIN)',
      obscure: true,
      kb: TextInputType.number,
    );
    if (p == null) return;
    _set(() => s.adminPin = p.trim());
    _toast(
      p.trim().isEmpty
          ? 'PIN removed (save to apply)'
          : 'PIN set (save to apply)',
    );
  }

  Future<void> _importSettings() async {
    final raw = await _prompt1('Paste settings JSON', lines: 10);
    if (raw == null || raw.trim().isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('expected a JSON object');
      }
      _syncText();
      _set(() {
        s.applyJson(decoded.cast<String, dynamic>()); // never touches keys/PIN
        _baseUrl.text = s.baseUrl;
        _apiKey.text = s.apiKey;
        _model.text = s.model;
        _prompt.text = s.systemPrompt;
      });
      _toast('Imported — review and Save');
    } catch (e) {
      _toast('Invalid JSON: $e');
    }
  }

  void _showLogs() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const _LogScreen()));
  }

  // --------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    if (!_unlocked) return _pinGate();
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirm('Discard changes?', 'You have unsaved changes.') &&
            context.mounted) {
          setState(() => _dirty = false);
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Admin'),
          actions: [
            TextButton.icon(
              onPressed: _dirty ? _save : null,
              icon: const Icon(Icons.save),
              label: const Text('Save'),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.only(bottom: 48),
          children: [
            _section('LLM provider'),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: DropdownButtonFormField<String>(
                key: ValueKey('provider-${s.provider}'),
                initialValue: s.provider,
                decoration: const InputDecoration(
                  labelText: 'Provider',
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final p in providers)
                    DropdownMenuItem(
                      value: p.id,
                      child: Row(
                        children: [
                          Text(p.label),
                          if ((s.keys[p.id] ?? '').isNotEmpty)
                            const Padding(
                              padding: EdgeInsets.only(left: 8),
                              child: Icon(
                                Icons.key,
                                size: 14,
                                color: jarvisCyan,
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
                onChanged: (v) => v == null ? null : _switchProvider(v),
              ),
            ),
            if (s.provider == 'local')
              ..._localPanel()
            else ...[
              _field(
                _baseUrl,
                'Base URL',
                hint: s.provider == 'ollama'
                    ? 'https://ollama.com  or  http://192.168.1.10:11434'
                    : s.spec.defaultUrl,
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: TextField(
                  controller: _apiKey,
                  obscureText: !_showKey,
                  onChanged: (_) => setState(() => _dirty = true),
                  decoration: InputDecoration(
                    labelText: '${s.spec.label} API key (Android Keystore)',
                    hintText: s.spec.keyHint,
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(
                        _showKey ? Icons.visibility_off : Icons.visibility,
                      ),
                      onPressed: () => setState(() => _showKey = !_showKey),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _model,
                        onChanged: (_) => setState(() => _dirty = true),
                        decoration: const InputDecoration(
                          labelText: 'Model',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _pickModel,
                      child: const Text('Browse'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    FilledButton.icon(
                      onPressed: _testing ? null : _testConnection,
                      icon: _testing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.network_check),
                      label: const Text('Test connection'),
                    ),
                  ],
                ),
              ),
            ],
            if (_testResult != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: SelectableText(
                  _testResult!,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            _section('Behaviour'),
            _field(_prompt, 'System prompt', lines: 5),
            _slider(
              'Temperature',
              s.temperature,
              0,
              1.5,
              15,
              (v) => s.temperature = v,
            ),
            SwitchListTile(
              title: const Text('Thinking / reasoning'),
              subtitle: const Text(
                'Keep off for voice — adds latency, and some models stop calling tools',
              ),
              value: s.think,
              onChanged: (v) => _set(() => s.think = v),
            ),
            _intSlider(
              'History sent (messages)',
              s.historyMessages,
              0,
              60,
              (v) => s.historyMessages = v,
            ),
            _intSlider(
              'Max tool rounds',
              s.maxToolRounds,
              0,
              8,
              (v) => s.maxToolRounds = v,
            ),
            _intSlider(
              'Request timeout (s)',
              s.requestTimeoutSec,
              10,
              180,
              (v) => s.requestTimeoutSec = v,
            ),
            _section('Tools'),
            SwitchListTile(
              title: const Text('calculator'),
              value: s.toolCalculator,
              onChanged: (v) => _set(() => s.toolCalculator = v),
            ),
            SwitchListTile(
              title: const Text('datetime_tool'),
              value: s.toolDatetime,
              onChanged: (v) => _set(() => s.toolDatetime = v),
            ),
            SwitchListTile(
              title: const Text('web_search'),
              value: s.toolWebSearch,
              onChanged: (v) => _set(() => s.toolWebSearch = v),
            ),
            SwitchListTile(
              title: const Text('Wikipedia, weather, news'),
              subtitle: const Text(
                'Free, no key: Wikipedia, Open-Meteo, Google News',
              ),
              value: s.toolInfo,
              onChanged: (v) => _set(() => s.toolInfo = v),
            ),
            SwitchListTile(
              title: const Text('Phone actions'),
              subtitle: const Text(
                'Call, SMS, WhatsApp, contacts, open apps, Chrome, Maps, alarms, timers, calendar, music',
              ),
              value: s.toolPhone,
              onChanged: (v) => _set(() => s.toolPhone = v),
            ),
            if (s.toolPhone)
              SwitchListTile(
                title: const Text('Confirm before calling / texting'),
                subtitle: const Text(
                  'Jarvis asks first; only a clear "yes" (or the Confirm button) goes ahead',
                ),
                value: s.confirmActions,
                onChanged: (v) => _set(() => s.confirmActions = v),
              ),
            if (s.toolPhone)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: DropdownButtonFormField<String>(
                  key: ValueKey('media-${s.mediaApp}'),
                  initialValue: s.mediaApp,
                  decoration: const InputDecoration(
                    labelText: 'Play media with',
                    helperText: 'Saying "on Spotify" / "on YouTube Music" / "on YouTube" overrides this',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: 'youtube',
                      child: Text('YouTube (plays the top video)'),
                    ),
                    DropdownMenuItem(
                      value: 'youtube_music',
                      child: Text('YouTube Music'),
                    ),
                    DropdownMenuItem(value: 'spotify', child: Text('Spotify')),
                    DropdownMenuItem(
                      value: 'custom',
                      child: Text('Other app (package name)'),
                    ),
                  ],
                  onChanged: (v) =>
                      v == null ? null : _set(() => s.mediaApp = v),
                ),
              ),
            if (s.toolPhone && s.mediaApp == 'custom')
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: TextFormField(
                  initialValue: s.mediaAppPackage,
                  onChanged: (v) => _set(() => s.mediaAppPackage = v.trim()),
                  decoration: const InputDecoration(
                    labelText: 'App package',
                    hintText: 'e.g. com.jio.media.jiobeatsmusic, com.gaana',
                    helperText: 'Must support Android "play from search" (most music apps do)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            _intSlider(
              'Web results',
              s.webSearchResults,
              1,
              8,
              (v) => s.webSearchResults = v,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: DropdownButtonFormField<String>(
                key: ValueKey('search-${s.searchProvider}'),
                initialValue: s.searchProvider,
                decoration: const InputDecoration(
                  labelText: 'Search engine',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'ddg',
                    child: Text('DuckDuckGo (free, no key, may bot-check)'),
                  ),
                  DropdownMenuItem(
                    value: 'brave',
                    child: Text('Brave Search API'),
                  ),
                  DropdownMenuItem(value: 'tavily', child: Text('Tavily')),
                ],
                onChanged: (v) =>
                    v == null ? null : _set(() => s.searchProvider = v),
              ),
            ),
            if (s.searchProvider == 'brave')
              _field(
                _braveKey,
                'Brave Search key',
                hint: 'X-Subscription-Token',
              ),
            if (s.searchProvider == 'tavily')
              _field(_tavilyKey, 'Tavily key', hint: 'tvly-…'),
            _section('Memory'),
            SwitchListTile(
              title: const Text('Remember things about me'),
              subtitle: const Text(
                'Short facts you tell Jarvis, saved only on this phone. They '
                'are sent with your requests to the model you chose above.',
              ),
              value: s.memory,
              onChanged: (v) => _set(() => s.memory = v),
            ),
            ListenableBuilder(
              listenable: Memory.instance,
              builder: (_, _) {
                final m = Memory.instance;
                return Column(
                  children: [
                    for (var i = 0; i < m.facts.length; i++)
                      ListTile(
                        dense: true,
                        title: Text(m.facts[i]),
                        trailing: IconButton(
                          tooltip: 'Forget',
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => m.forget(i + 1),
                        ),
                      ),
                    ListTile(
                      leading: const Icon(Icons.add),
                      title: Text(
                        'Add a fact (${m.facts.length} of ${Memory.maxFacts})',
                      ),
                      onTap: () async {
                        final t = await _prompt1('Remember that…');
                        if (t == null || t.trim().isEmpty) return;
                        _toast(await m.remember(t));
                      },
                    ),
                    if (m.facts.isNotEmpty)
                      ListTile(
                        leading: const Icon(Icons.delete_outline),
                        title: const Text('Forget everything'),
                        onTap: () async {
                          if (await _confirm(
                            'Forget everything?',
                            'Deletes all remembered facts from this phone.',
                          )) {
                            await m.clear();
                          }
                        },
                      ),
                  ],
                );
              },
            ),
            _section('Speak first'),
            SwitchListTile(
              title: const Text('Let Jarvis speak first'),
              subtitle: const Text(
                'He reads new messages and tells you when something matters. '
                'One-time codes are skipped. Works while Jarvis is open or in '
                'the background, not after you swipe him away.',
              ),
              value: s.proactive,
              onChanged: (v) => _set(() => s.proactive = v),
            ),
            if (s.proactive) ...[
              OnResume(
                builder: (_) => Column(
                  children: [
                    _permissionTile(
                      'Notification access',
                      'Needed to see messages. If Android blocks it: App info '
                          '→ ⋮ → Allow restricted settings, then try again.',
                      Proactive.hasAccess(),
                      Proactive.openAccess,
                    ),
                    _permissionTile(
                      'Calendar',
                      'For event reminders and the morning briefing.',
                      Proactive.hasCalendar(),
                      Proactive.askCalendar,
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Wrap(
                  spacing: 8,
                  children: [
                    for (final e in messageApps.entries)
                      FilterChip(
                        label: Text(e.value),
                        selected: s.proactiveApps.contains(e.key),
                        onSelected: (on) => _set(
                          () => s.proactiveApps = [
                            for (final p in s.proactiveApps)
                              if (p != e.key) p,
                            if (on) e.key,
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              SwitchListTile(
                title: const Text('Only with headphones'),
                subtitle: const Text('Never read messages on the loudspeaker'),
                value: s.proactiveHeadsetOnly,
                onChanged: (v) => _set(() => s.proactiveHeadsetOnly = v),
              ),
              SwitchListTile(
                title: const Text('Let my cloud model read messages'),
                subtitle: const Text(
                  'Off: only the on-device Gemma model reads them. Without it '
                  'Jarvis just says who wrote.',
                ),
                value: s.proactiveCloud,
                onChanged: (v) => _set(() => s.proactiveCloud = v),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: TextFormField(
                  initialValue: s.proactiveNote,
                  onChanged: (v) => _set(() => s.proactiveNote = v),
                  maxLines: 3,
                  minLines: 1,
                  decoration: const InputDecoration(
                    labelText: 'Your rules (optional)',
                    hintText:
                        'Always tell me about Mom. Ignore the office group.',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              _intSlider(
                'Speak first at most this often per hour',
                s.proactiveMaxPerHour,
                1,
                20,
                (v) => s.proactiveMaxPerHour = v,
              ),
              _intSlider(
                'Quiet from (hour)',
                s.quietStart,
                0,
                23,
                (v) => s.quietStart = v,
              ),
              _intSlider(
                'Quiet until (hour)',
                s.quietEnd,
                0,
                23,
                (v) => s.quietEnd = v,
              ),
              _intSlider(
                'Event reminder, minutes before (0 = off)',
                s.eventLeadMinutes,
                0,
                60,
                (v) => s.eventLeadMinutes = v,
                step: 5,
              ),
              SwitchListTile(
                title: const Text('Morning briefing'),
                subtitle: const Text(
                  'When you first use the phone: weather, events, messages',
                ),
                value: s.morningBrief,
                onChanged: (v) => _set(() => s.morningBrief = v),
              ),
              if (s.morningBrief)
                _intSlider(
                  'Briefing from (hour)',
                  s.briefHour,
                  4,
                  12,
                  (v) => s.briefHour = v,
                ),
            ],
            _section('Voice — speech output (Jarvis medium, on-device)'),
            _slider(
              'Speaking pace (length scale, higher = slower)',
              s.ttsLengthScale,
              0.7,
              1.6,
              18,
              (v) => s.ttsLengthScale = v,
            ),
            _slider(
              'Expressiveness (noise scale)',
              s.ttsNoiseScale,
              0.2,
              1.0,
              16,
              (v) => s.ttsNoiseScale = v,
            ),
            _slider(
              'Rhythm variation (noise W)',
              s.ttsNoiseW,
              0.2,
              1.2,
              20,
              (v) => s.ttsNoiseW = v,
            ),
            _intSlider(
              'TTS threads',
              s.ttsThreads,
              1,
              4,
              (v) => s.ttsThreads = v,
            ),
            SwitchListTile(
              title: const Text('Speak replies to typed messages'),
              value: s.speakReplies,
              onChanged: (v) => _set(() => s.speakReplies = v),
            ),
            ListTile(
              leading: const Icon(Icons.record_voice_over),
              title: const Text('Test voice'),
              onTap: _testVoice,
            ),
            _section('Voice — listening'),
            SwitchListTile(
              title: const Text('Wake word: "Hey Jarvis"'),
              subtitle: const Text(
                'Offline. Listens while Jarvis is idle, also in the '
                'background (shows a notification). Uses some battery.',
              ),
              value: s.wakeWord,
              onChanged: (v) async {
                if (v) {
                  await Permission.microphone.request();
                  await Permission.notification.request();
                }
                _set(() => s.wakeWord = v);
              },
            ),
            if (s.wakeWord) ...[
              _slider(
                'Wake word sensitivity (higher = hears it more easily, '
                'more false wakes)',
                s.wakeSensitivity,
                0,
                1,
                10,
                (v) => s.wakeSensitivity = v,
              ),
              FutureBuilder<bool>(
                future: WakeWord.canOpenFromBackground(),
                builder: (_, snap) => ListTile(
                  leading: Icon(
                    snap.data == true ? Icons.check_circle : Icons.info_outline,
                    color: snap.data == true ? Colors.greenAccent : null,
                  ),
                  title: const Text('Open Jarvis from the background'),
                  subtitle: Text(
                    snap.data == true
                        ? 'Allowed — "Hey Jarvis" opens Jarvis over other apps.'
                        : 'Not allowed — from other apps you\'ll get a "tap to '
                              'talk" notification instead. Tap to allow '
                              '"Display over other apps".',
                  ),
                  onTap: snap.data == true
                      ? null
                      : () async {
                          await WakeWord.requestOpenFromBackground();
                          setState(() {});
                        },
                ),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: DropdownButtonFormField<String>(
                key: ValueKey('stt-${s.sttEngine}'),
                initialValue: s.sttEngine == 'groq' ? 'android' : s.sttEngine,
                decoration: const InputDecoration(
                  labelText: 'Speech recognition',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'android',
                    child: Text('Android speech recogniser'),
                  ),
                  DropdownMenuItem(
                    value: 'moonshine',
                    child: Text('Moonshine tiny (bundled, offline)'),
                  ),
                ],
                onChanged: (v) =>
                    v == null ? null : _set(() => s.sttEngine = v),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: DropdownButtonFormField<String>(
                key: ValueKey('mode-${s.listenMode}'),
                initialValue: s.listenMode,
                decoration: const InputDecoration(
                  labelText: 'Talk mode',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'duplex',
                    child: Text('Hands-free (tap orb, talk any time)'),
                  ),
                  DropdownMenuItem(
                    value: 'ptt',
                    child: Text('Push-to-talk (hold orb while speaking)'),
                  ),
                ],
                onChanged: (v) =>
                    v == null ? null : _set(() => s.listenMode = v),
              ),
            ),
            if (s.sttEngine == 'groq') ...[
              if ((s.keys['groq'] ?? '').isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    'Needs a Groq key: pick provider "Groq" above, paste the key, Save.',
                    style: TextStyle(color: Colors.amber, fontSize: 12),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: TextFormField(
                  initialValue: s.sttPrompt,
                  onChanged: (v) => _set(() => s.sttPrompt = v),
                  decoration: const InputDecoration(
                    labelText: 'Spelling hints (optional)',
                    hintText: 'Names Whisper should get right, e.g. Jarvis, Dheeraj, Sarvam',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ],
            if (s.sttEngine != 'moonshine') ...[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: TextFormField(
                  initialValue: s.sttLanguage,
                  onChanged: (v) => _set(() => s.sttLanguage = v.trim()),
                  decoration: const InputDecoration(
                    labelText: 'Language',
                    hintText: 'en-IN, en-GB, hi-IN … (empty = phone default)',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              if (s.sttEngine == 'android')
                SwitchListTile(
                  title: const Text('Silence Google\'s beep'),
                  subtitle: const Text(
                    'Mutes media/notification sounds only while Jarvis is listening',
                  ),
                  value: s.sttMuteBeep,
                  onChanged: (v) => _set(() => s.sttMuteBeep = v),
                ),
              if (s.sttEngine == 'android')
                SwitchListTile(
                  title: const Text('On-device only (offline)'),
                  subtitle: Text(
                    s.sttOnDevice
                        ? 'Audio never leaves the phone. Falls back to Moonshine '
                              'if your language has no offline pack.'
                        : 'Google may send your audio to its servers',
                  ),
                  value: s.sttOnDevice,
                  onChanged: (v) => _set(() => s.sttOnDevice = v),
                ),
            ],
            _slider(
              'VAD threshold (barge-in / Moonshine)',
              s.vadThreshold,
              0.2,
              0.9,
              14,
              (v) => s.vadThreshold = v,
            ),
            _slider(
              'End-of-turn silence (s)',
              s.vadMinSilence,
              0.3,
              2.0,
              17,
              (v) => s.vadMinSilence = v,
            ),
            _slider(
              'Min speech (s)',
              s.vadMinSpeech,
              0.1,
              1.0,
              9,
              (v) => s.vadMinSpeech = v,
            ),
            _slider(
              'Max utterance (s)',
              s.vadMaxSpeech,
              5,
              30,
              25,
              (v) => s.vadMaxSpeech = v,
            ),
            if (s.sttEngine == 'moonshine')
              _intSlider(
                'STT threads',
                s.sttThreads,
                1,
                4,
                (v) => s.sttThreads = v,
              ),
            SwitchListTile(
              title: const Text('Barge-in'),
              subtitle: const Text(
                'Talk over Jarvis — while it speaks or is still thinking / searching — to interrupt',
              ),
              value: s.bargeIn,
              onChanged: (v) => _set(() => s.bargeIn = v),
            ),
            _intSlider(
              'Barge-in after (ms of speech)',
              s.bargeInMs,
              100,
              1000,
              (v) => s.bargeInMs = v,
              step: 50,
            ),
            SwitchListTile(
              title: const Text('Echo cancellation'),
              value: s.echoCancel,
              onChanged: (v) => _set(() => s.echoCancel = v),
            ),
            SwitchListTile(
              title: const Text('Speakerphone'),
              subtitle: const Text(
                'Loudspeaker when on, earpiece when off. A connected headset or Bluetooth device always wins.',
              ),
              value: s.speakerphone,
              onChanged: (v) => _set(() => s.speakerphone = v),
            ),
            SwitchListTile(
              title: const Text('Keep screen on'),
              value: s.keepScreenOn,
              onChanged: (v) => _set(() => s.keepScreenOn = v),
            ),
            _section('Security'),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: Text(
                s.adminPin.isEmpty
                    ? 'Set admin PIN'
                    : 'Change / remove admin PIN',
              ),
              onTap: _setPin,
            ),
            _section('Data & maintenance'),
            ListTile(
              leading: const Icon(Icons.delete_sweep_outlined),
              title: Text(
                'Clear conversation (${widget.convo.messages.length} messages)',
              ),
              onTap: () async {
                if (await _confirm(
                  'Clear conversation?',
                  'This cannot be undone.',
                )) {
                  await widget.convo.clear();
                  setState(() {});
                  _toast('Conversation cleared');
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.copy_all_outlined),
              title: const Text('Copy conversation to clipboard'),
              onTap: () {
                Clipboard.setData(
                  ClipboardData(text: widget.convo.exportText()),
                );
                _toast('Copied');
              },
            ),
            ListTile(
              leading: const Icon(Icons.upload_outlined),
              title: const Text('Export settings (no secrets)'),
              onTap: () {
                Clipboard.setData(
                  ClipboardData(text: widget.store.exportJson()),
                );
                _toast('Settings JSON copied');
              },
            ),
            ListTile(
              leading: const Icon(Icons.download_outlined),
              title: const Text('Import settings'),
              onTap: _importSettings,
            ),
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: const Text('Reset to defaults (keeps key & PIN)'),
              onTap: () async {
                if (await _confirm(
                  'Reset settings?',
                  'All tuning returns to defaults.',
                )) {
                  await widget.store.resetDefaults();
                  await widget.voice.applySettings(widget.store.s);
                  setState(() {
                    s = _clone(widget.store.s);
                    _baseUrl.text = s.baseUrl;
                    _apiKey.text = s.apiKey;
                    _model.text = s.model;
                    _prompt.text = s.systemPrompt;
                    _dirty = false;
                  });
                  _toast('Defaults restored');
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.hearing),
              title: const Text('Test barge-in recognition'),
              subtitle: const Text(
                'Feeds Android/data/…/files/sttfed.wav to the recogniser like a barge-in',
              ),
              onTap: () async {
                final dir = await getExternalStorageDirectory();
                final r = await widget.voice.testFedRecognition(
                  '${dir?.path}/sttfed.wav',
                );
                _toast(r);
              },
            ),
            ListTile(
              leading: const Icon(Icons.inventory_2_outlined),
              title: const Text('Re-unpack voice models on next launch'),
              subtitle: Text(
                ModelFiles.root,
                style: const TextStyle(fontSize: 11),
              ),
              onTap: () async {
                await ModelFiles.invalidate();
                _toast('Models will be re-copied next launch');
              },
            ),
            ListTile(
              leading: const Icon(Icons.receipt_long_outlined),
              title: const Text('Logs & latency'),
              subtitle: const Text('LLM first-token, STT, TTS timings, errors'),
              onTap: _showLogs,
            ),
          ],
        ),
      ),
    );
  }

  Widget _pinGate() {
    final c = TextEditingController();
    void check() {
      if (c.text.trim() == s.adminPin) {
        setState(() => _unlocked = true);
      } else {
        _toast('Wrong PIN');
        c.clear();
      }
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Admin')),
      body: Center(
        child: SizedBox(
          width: 220,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock, size: 48, color: jarvisCyan),
              const SizedBox(height: 16),
              TextField(
                controller: c,
                obscureText: true,
                autofocus: true,
                keyboardType: TextInputType.number,
                textAlign: TextAlign.center,
                decoration: const InputDecoration(
                  labelText: 'PIN',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => check(),
              ),
              const SizedBox(height: 12),
              FilledButton(onPressed: check, child: const Text('Unlock')),
            ],
          ),
        ),
      ),
    );
  }

  Widget _permissionTile(
    String title,
    String why,
    Future<bool> granted,
    Future<void> Function() ask,
  ) => FutureBuilder<bool>(
    future: granted,
    builder: (_, snap) {
      final ok = snap.data == true;
      return ListTile(
        leading: Icon(
          ok ? Icons.check_circle : Icons.info_outline,
          color: ok ? Colors.greenAccent : Colors.amber,
        ),
        title: Text(title),
        subtitle: Text(ok ? 'Allowed' : '$why Tap to allow.'),
        onTap: ok ? null : ask,
      );
    },
  );

  Widget _section(String t) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 24, 16, 4),
    child: Text(
      t.toUpperCase(),
      style: const TextStyle(
        color: jarvisCyan,
        fontSize: 12,
        letterSpacing: 1.2,
      ),
    ),
  );

  Widget _field(
    TextEditingController c,
    String label, {
    String? hint,
    int lines = 1,
  }) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    child: TextField(
      controller: c,
      minLines: lines > 1 ? 3 : 1,
      maxLines: lines,
      onChanged: (_) => setState(() => _dirty = true),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
      ),
    ),
  );

  // ------------------------------------------------------ on-device LLM panel

  List<Widget> _localPanel() {
    final m = localModelById(s.model);
    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: DropdownButtonFormField<String>(
          key: ValueKey('local-${m.id}'),
          initialValue: m.id,
          decoration: const InputDecoration(
            labelText: 'Model',
            border: OutlineInputBorder(),
          ),
          items: [
            for (final x in localModels)
              DropdownMenuItem(value: x.id, child: Text(x.label)),
          ],
          onChanged: (v) {
            if (v == null) return;
            _set(() {
              s.model = v;
              _model.text = v;
            });
          },
        ),
      ),
      _field(
        _baseUrl,
        'Download from (optional)',
        hint: 'empty = Hugging Face; or http://<mac-ip>:8766/${m.file}',
      ),
      FutureBuilder<bool>(
        key: ValueKey('dl-${m.id}-$_localTick'),
        future: LocalLlm.isDownloaded(m),
        builder: (context, snap) {
          final have = snap.data ?? false;
          return ValueListenableBuilder<double?>(
            valueListenable: LocalLlm.download,
            builder: (context, p, _) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (p != null) ...[
                    LinearProgressIndicator(value: p == 0 ? null : p),
                    const SizedBox(height: 4),
                    Text(
                      'Downloading ${(p * 100).toStringAsFixed(0)}% of '
                      '${m.sizeGb} GB — keep the app open',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ] else
                    Text(
                      have
                          ? '✅ Downloaded (${m.sizeGb} GB). Works in airplane mode.'
                          : 'Not downloaded — ${m.sizeGb} GB, needs ~${m.minRamGb} GB RAM. '
                                'One-time download; after that nothing goes online.',
                      style: const TextStyle(fontSize: 12),
                    ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      if (p != null)
                        OutlinedButton(
                          onPressed: LocalLlm.cancelFetch,
                          child: const Text('Pause'),
                        )
                      else if (!have)
                        FilledButton.icon(
                          onPressed: () => _download(m),
                          icon: const Icon(Icons.download),
                          label: const Text('Download'),
                        ),
                      if (have && p == null) ...[
                        FilledButton.icon(
                          onPressed: _testing ? null : _testConnection,
                          icon: const Icon(Icons.play_arrow),
                          label: const Text('Load & test'),
                        ),
                        OutlinedButton(
                          onPressed: () => _deleteModel(m),
                          child: const Text('Delete'),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
      ValueListenableBuilder<String>(
        valueListenable: LocalLlm.status,
        builder: (context, st, _) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
          child: Text(
            'Engine: $st',
            style: const TextStyle(fontSize: 12, color: Colors.white70),
          ),
        ),
      ),
      if (_testing)
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: LinearProgressIndicator(),
        ),
      if (_testResult != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: SelectableText(
            _testResult!,
            style: const TextStyle(fontSize: 12),
          ),
        ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: DropdownButtonFormField<String>(
          key: ValueKey('backend-${s.localBackend}'),
          initialValue: s.localBackend,
          decoration: const InputDecoration(
            labelText: 'Run on',
            border: OutlineInputBorder(),
          ),
          items: const [
            DropdownMenuItem(
              value: 'gpu',
              child: Text('GPU (fastest; falls back to CPU)'),
            ),
            DropdownMenuItem(value: 'cpu', child: Text('CPU')),
          ],
          onChanged: (v) => v == null ? null : _set(() => s.localBackend = v),
        ),
      ),
      _intSlider(
        'Context window (tokens)',
        s.localMaxTokens,
        2048,
        8192,
        (v) => s.localMaxTokens = v,
        step: 1024,
      ),
    ];
  }

  int _localTick = 0;

  Future<void> _download(LocalModel m) async {
    _syncText();
    final url = s.baseUrl.trim().isEmpty ? m.hfUrl : s.baseUrl.trim();
    try {
      final f = LocalLlm.fetch(m, url);
      setState(() {});
      await f;
      if (mounted) _toast('${m.id} downloaded');
    } catch (e) {
      if (mounted) _toast('Download failed: $e');
    } finally {
      if (mounted) setState(() => _localTick++);
    }
  }

  Future<void> _deleteModel(LocalModel m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${m.id}?'),
        content: Text('Frees ${m.sizeGb} GB. You can download it again later.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await LocalLlm.delete(m);
    if (mounted) setState(() => _localTick++);
  }

  Widget _slider(
    String label,
    double value,
    double min,
    double max,
    int divisions,
    void Function(double) onChanged,
  ) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$label: ${value.toStringAsFixed(2)}',
          style: const TextStyle(fontSize: 13),
        ),
        Slider(
          value: value.clamp(min, max),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: (v) =>
              _set(() => onChanged(double.parse(v.toStringAsFixed(3)))),
        ),
      ],
    ),
  );

  Widget _intSlider(
    String label,
    int value,
    int min,
    int max,
    void Function(int) onChanged, {
    int step = 1,
  }) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('$label: $value', style: const TextStyle(fontSize: 13)),
        Slider(
          value: value.clamp(min, max).toDouble(),
          min: min.toDouble(),
          max: max.toDouble(),
          divisions: (max - min) ~/ step,
          onChanged: (v) => _set(() => onChanged(v.round())),
        ),
      ],
    ),
  );
}

class _LogScreen extends StatelessWidget {
  const _LogScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Logs'),
        actions: [
          IconButton(
            tooltip: 'Copy',
            icon: const Icon(Icons.copy),
            onPressed: () => Clipboard.setData(
              ClipboardData(text: AppLog.I.lines.join('\n')),
            ),
          ),
          IconButton(
            tooltip: 'Clear',
            icon: const Icon(Icons.delete_outline),
            onPressed: AppLog.I.clear,
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: AppLog.I,
        builder: (_, _) => ListView.builder(
          reverse: true,
          padding: const EdgeInsets.all(8),
          itemCount: AppLog.I.lines.length,
          itemBuilder: (_, i) => Text(
            AppLog.I.lines[AppLog.I.lines.length - 1 - i],
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
          ),
        ),
      ),
    );
  }
}
