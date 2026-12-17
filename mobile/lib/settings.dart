import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

const defaultSystemPrompt =
    'You are Jarvis, a helpful AI assistant. Be concise, accurate, and helpful; '
    'keep your responses short and to the point. If you don\'t know the answer, '
    'say you don\'t know. You are Jarvis — never claim to be made by any model '
    'vendor. When a question needs current information (news, weather, prices), '
    'use the web_search tool. If a tool fails or returns nothing useful, say '
    'so plainly — never guess at facts you could not verify.';

enum ApiKind { local, ollama, openai }

/// An LLM backend. Everything except Ollama speaks the OpenAI
/// /chat/completions format (streaming SSE + tool_calls).
class ProviderSpec {
  const ProviderSpec(
    this.id,
    this.label,
    this.kind,
    this.defaultUrl,
    this.defaultModel,
    this.keyHint,
  );
  final String id, label, defaultUrl, defaultModel, keyHint;
  final ApiKind kind;
}

const providers = <ProviderSpec>[
  // URL slot = where to download the model from (empty = Hugging Face).
  ProviderSpec(
    'local',
    'On-device (offline, Gemma 4)',
    ApiKind.local,
    '',
    'gemma-4-E4B-it',
    '',
  ),
  ProviderSpec(
    'ollama',
    'Ollama (cloud or LAN)',
    ApiKind.ollama,
    'https://ollama.com',
    'glm-5.3-flash',
    'ollama.com key — empty for a LAN server',
  ),
  ProviderSpec(
    'groq',
    'Groq',
    ApiKind.openai,
    'https://api.groq.com/openai/v1',
    'openai/gpt-oss-120b',
    'gsk_…',
  ),
  ProviderSpec(
    'gemini',
    'Google Gemini',
    ApiKind.openai,
    'https://generativelanguage.googleapis.com/v1beta/openai',
    'gemini-flash-latest',
    'AI Studio key (AIza…)',
  ),
  ProviderSpec(
    'sarvam',
    'Sarvam AI',
    ApiKind.openai,
    'https://api.sarvam.ai/v2',
    'sarvam-105b',
    'api-subscription-key',
  ),
  ProviderSpec(
    'xai',
    'xAI Grok',
    ApiKind.openai,
    'https://api.x.ai/v1',
    'grok-4-fast',
    'xai-…',
  ),
  ProviderSpec(
    'custom',
    'Other OpenAI-compatible',
    ApiKind.openai,
    'https://api.openai.com/v1',
    'gpt-4o-mini',
    'Bearer key',
  ),
];

ProviderSpec providerById(String id) =>
    providers.firstWhere((p) => p.id == id, orElse: () => providers.first);

/// All tunables. Non-secret values live in SharedPreferences as one JSON blob;
/// API keys and the admin PIN live in the Android Keystore via secure storage.
class Settings {
  // LLM — per-provider URL / model / key; the getters below read the active one.
  String provider = 'local';
  Map<String, String> urls = {};
  Map<String, String> models = {};
  Map<String, String> keys = {}; // secret: stored in the Keystore, not the JSON

  ProviderSpec get spec => providerById(provider);
  String get baseUrl => urls[provider] ?? spec.defaultUrl;
  set baseUrl(String v) => urls[provider] = v;
  String get model => models[provider] ?? spec.defaultModel;
  set model(String v) => models[provider] = v;
  String get apiKey => keys[provider] ?? '';
  set apiKey(String v) => keys[provider] = v;

  /// A local Ollama server needs no key; every hosted API does.
  bool get needsKey =>
      spec.kind == ApiKind.openai ||
      (spec.kind == ApiKind.ollama && baseUrl.contains('ollama.com'));

  // On-device LLM
  String localBackend = 'gpu'; // gpu (falls back to cpu) | cpu
  int localMaxTokens = 4096; // context window: history + tools + reply

  double temperature = 0.7;
  bool think = false;
  String systemPrompt = defaultSystemPrompt;
  int historyMessages = 20;
  int maxToolRounds = 4;
  int requestTimeoutSec = 60;

  // Tools
  bool toolCalculator = true;
  bool toolDatetime = true;
  bool toolWebSearch = true;
  bool toolInfo = true; // wikipedia, weather, news
  bool wakeWord = false; // "Hey Jarvis" (offline, always-on mic)
  double wakeSensitivity = 0.5; // 0..1
  int webSearchResults = 3;

  bool memory = true; // facts about the user, kept on the phone

  // Speak first (proactive.dart)
  bool proactive = false;
  bool proactiveCloud = false; // message text may go to a cloud LLM
  bool proactiveHeadsetOnly = false;
  List<String> proactiveApps = ['com.whatsapp', 'com.whatsapp.w4b'];
  String proactiveNote = ''; // the user's own rules, in plain words
  int proactiveMaxPerHour = 6;
  int quietStart = 22, quietEnd = 7; // hours; equal = no quiet hours
  bool morningBrief = true;
  int briefHour = 7;
  int eventLeadMinutes = 10; // 0 = no reminders

  /// May message and calendar contents be given to the main model?
  bool get privateToModel => spec.kind == ApiKind.local || proactiveCloud;
  bool toolPhone = true; // calls, SMS, WhatsApp, apps, Chrome, Maps, alarms…
  bool confirmActions = true; // calls & SMS wait for the user's "yes"
  String mediaApp = 'youtube'; // youtube | youtube_music | spotify | custom
  String mediaAppPackage =
      ''; // custom: Android package, e.g. com.jio.media.jiobeatsmusic
  String searchProvider = 'ddg'; // ddg | brave | tavily (keys in `keys`)

  // Voice
  double ttsLengthScale = 1.15; // official jarvis config value; higher = slower
  double ttsNoiseScale = 0.667;
  double ttsNoiseW = 0.8;
  int ttsThreads = 2;
  int sttThreads = 2;
  String sttEngine =
      'android'; // android | groq (Whisper, cloud) | moonshine (offline)
  bool sttOnDevice =
      true; // android: on-device recogniser only — audio never leaves the phone
  String listenMode = 'duplex'; // duplex (hands-free) | ptt (hold to talk)
  String groqSttModel = 'whisper-large-v3-turbo';
  String sttPrompt = ''; // Whisper hint: names / words it should spell right
  String sttLanguage = ''; // BCP-47 like en-IN, hi-IN; empty = phone default
  bool sttPreferOffline = false;
  bool sttMuteBeep =
      true; // hide Google's start/stop beep (mutes media while listening)
  double vadThreshold = 0.5;
  double vadMinSilence = 0.8; // seconds of silence that ends your turn
  double vadMinSpeech = 0.25;
  double vadMaxSpeech = 20.0;
  bool bargeIn = true;
  int bargeInMs = 300; // continuous speech needed to interrupt Jarvis
  bool speakerphone = true;
  bool echoCancel = true;
  bool speakReplies = true; // speak text-typed replies too
  bool keepScreenOn = true;

  // Secret (not in the JSON blob)
  String adminPin = '';

  Map<String, dynamic> toJson() => {
    'provider': provider,
    'urls': urls,
    'models': models,
    'temperature': temperature,
    'think': think,
    'systemPrompt': systemPrompt,
    'historyMessages': historyMessages,
    'maxToolRounds': maxToolRounds,
    'requestTimeoutSec': requestTimeoutSec,
    'toolCalculator': toolCalculator,
    'toolDatetime': toolDatetime,
    'toolWebSearch': toolWebSearch,
    'toolInfo': toolInfo,
    'wakeWord': wakeWord,
    'wakeSensitivity': wakeSensitivity,
    'webSearchResults': webSearchResults,
    'memory': memory,
    'proactive': proactive,
    'proactiveCloud': proactiveCloud,
    'proactiveHeadsetOnly': proactiveHeadsetOnly,
    'proactiveApps': proactiveApps,
    'proactiveNote': proactiveNote,
    'proactiveMaxPerHour': proactiveMaxPerHour,
    'quietStart': quietStart,
    'quietEnd': quietEnd,
    'morningBrief': morningBrief,
    'briefHour': briefHour,
    'eventLeadMinutes': eventLeadMinutes,
    'searchProvider': searchProvider,
    'toolPhone': toolPhone,
    'confirmActions': confirmActions,
    'mediaApp': mediaApp,
    'mediaAppPackage': mediaAppPackage,
    'ttsLengthScale': ttsLengthScale,
    'ttsNoiseScale': ttsNoiseScale,
    'ttsNoiseW': ttsNoiseW,
    'ttsThreads': ttsThreads,
    'sttThreads': sttThreads,
    'sttEngine': sttEngine,
    'listenMode': listenMode,
    'groqSttModel': groqSttModel,
    'sttPrompt': sttPrompt,
    'sttLanguage': sttLanguage,
    'sttPreferOffline': sttPreferOffline,
    'sttOnDevice': sttOnDevice,
    'offline1': true,
    'sttMuteBeep': sttMuteBeep,
    'vadThreshold': vadThreshold,
    'vadMinSilence': vadMinSilence,
    'vadMinSpeech': vadMinSpeech,
    'vadMaxSpeech': vadMaxSpeech,
    'bargeIn': bargeIn,
    'bargeInMs': bargeInMs,
    'speakerphone': speakerphone,
    'echoCancel': echoCancel,
    'speakReplies': speakReplies,
    'keepScreenOn': keepScreenOn,
    'localBackend': localBackend,
    'localMaxTokens': localMaxTokens,
  };

  void applyJson(Map<String, dynamic> j) {
    T v<T>(String k, T cur) {
      final x = j[k];
      if (x == null) return cur;
      if (T == double && x is num) return x.toDouble() as T;
      if (T == int && x is num) return x.toInt() as T;
      return x is T ? x : cur;
    }

    provider = v('provider', provider);
    Map<String, String> strMap(String k, Map<String, String> cur) =>
        j[k] is Map ? (j[k] as Map).map((a, b) => MapEntry('$a', '$b')) : cur;
    urls = strMap('urls', urls);
    models = strMap('models', models);
    // v1 settings had a single Ollama baseUrl/model.
    if (j['baseUrl'] is String) urls.putIfAbsent('ollama', () => j['baseUrl']);
    if (j['model'] is String && j['model'] != 'nemotron-3-nano:30b') {
      models.putIfAbsent('ollama', () => j['model']);
    }
    temperature = v('temperature', temperature);
    think = v('think', think);
    systemPrompt = v('systemPrompt', systemPrompt);
    historyMessages = v('historyMessages', historyMessages);
    maxToolRounds = v('maxToolRounds', maxToolRounds);
    requestTimeoutSec = v('requestTimeoutSec', requestTimeoutSec);
    toolCalculator = v('toolCalculator', toolCalculator);
    toolDatetime = v('toolDatetime', toolDatetime);
    toolWebSearch = v('toolWebSearch', toolWebSearch);
    toolInfo = v('toolInfo', toolInfo);
    wakeWord = v('wakeWord', wakeWord);
    wakeSensitivity = v('wakeSensitivity', wakeSensitivity);
    webSearchResults = v('webSearchResults', webSearchResults);
    memory = v('memory', memory);
    proactive = v('proactive', proactive);
    proactiveCloud = v('proactiveCloud', proactiveCloud);
    proactiveHeadsetOnly = v('proactiveHeadsetOnly', proactiveHeadsetOnly);
    if (j['proactiveApps'] is List) {
      proactiveApps = [for (final p in j['proactiveApps'] as List) '$p'];
    }
    proactiveNote = v('proactiveNote', proactiveNote);
    proactiveMaxPerHour = v('proactiveMaxPerHour', proactiveMaxPerHour);
    quietStart = v('quietStart', quietStart);
    quietEnd = v('quietEnd', quietEnd);
    morningBrief = v('morningBrief', morningBrief);
    briefHour = v('briefHour', briefHour);
    eventLeadMinutes = v('eventLeadMinutes', eventLeadMinutes);
    searchProvider = v('searchProvider', searchProvider);
    toolPhone = v('toolPhone', toolPhone);
    confirmActions = v('confirmActions', confirmActions);
    mediaApp = v('mediaApp', mediaApp);
    mediaAppPackage = v('mediaAppPackage', mediaAppPackage);
    ttsLengthScale = v('ttsLengthScale', ttsLengthScale);
    ttsNoiseScale = v('ttsNoiseScale', ttsNoiseScale);
    ttsNoiseW = v('ttsNoiseW', ttsNoiseW);
    ttsThreads = v('ttsThreads', ttsThreads);
    sttThreads = v('sttThreads', sttThreads);
    sttEngine = v('sttEngine', sttEngine);
    listenMode = v('listenMode', listenMode);
    groqSttModel = v('groqSttModel', groqSttModel);
    sttPrompt = v('sttPrompt', sttPrompt);
    sttLanguage = v('sttLanguage', sttLanguage);
    sttPreferOffline = v('sttPreferOffline', sttPreferOffline);
    sttOnDevice = v('sttOnDevice', sttOnDevice);
    // One-time switch to the fully offline setup (on-device LLM + STT).
    if (j['offline1'] != true) {
      provider = 'local';
      sttOnDevice = true;
      if (sttEngine == 'groq') sttEngine = 'android';
    }
    sttMuteBeep = v('sttMuteBeep', sttMuteBeep);
    vadThreshold = v('vadThreshold', vadThreshold);
    vadMinSilence = v('vadMinSilence', vadMinSilence);
    vadMinSpeech = v('vadMinSpeech', vadMinSpeech);
    vadMaxSpeech = v('vadMaxSpeech', vadMaxSpeech);
    bargeIn = v('bargeIn', bargeIn);
    bargeInMs = v('bargeInMs', bargeInMs);
    speakerphone = v('speakerphone', speakerphone);
    echoCancel = v('echoCancel', echoCancel);
    speakReplies = v('speakReplies', speakReplies);
    keepScreenOn = v('keepScreenOn', keepScreenOn);
    localBackend = v('localBackend', localBackend);
    localMaxTokens = v('localMaxTokens', localMaxTokens);
  }
}

class SettingsStore extends ChangeNotifier {
  static const _prefsKey = 'jarvis_settings_v1';
  static const _keyApiV1 = 'ollama_api_key';
  static const _keyApis = 'provider_keys';
  static const _keyPin = 'admin_pin';
  final _secure = const FlutterSecureStorage();

  Settings s = Settings();

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw != null) {
      try {
        s.applyJson(jsonDecode(raw) as Map<String, dynamic>);
      } catch (_) {}
    }
    final rawKeys = await _secure.read(key: _keyApis);
    if (rawKeys != null) {
      s.keys = (jsonDecode(rawKeys) as Map).map((a, b) => MapEntry('$a', '$b'));
    } else {
      final v1 = await _secure.read(key: _keyApiV1);
      if (v1 != null && v1.isNotEmpty) s.keys['ollama'] = v1;
    }
    s.adminPin = await _secure.read(key: _keyPin) ?? '';
    notifyListeners();
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(s.toJson()));
    await _secure.write(key: _keyApis, value: jsonEncode(s.keys));
    await _secure.write(key: _keyPin, value: s.adminPin);
    notifyListeners();
  }

  /// Settings as JSON without secrets — safe to copy/paste between devices.
  String exportJson() => const JsonEncoder.withIndent('  ').convert(s.toJson());

  Future<void> importJson(String raw) async {
    s.applyJson(jsonDecode(raw) as Map<String, dynamic>);
    await save();
  }

  Future<void> resetDefaults({bool keepSecrets = true}) async {
    final keys = Map<String, String>.from(s.keys), pin = s.adminPin;
    s = Settings();
    if (keepSecrets) {
      s.keys = keys;
      s.adminPin = pin;
    }
    await save();
  }
}
