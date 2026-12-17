import 'dart:async';

// One theme system: flutter_markdown_plus reads Theme from flutter/material,
// so the app must use it too (material_ui's Theme is invisible to it — that
// is what made replies render black).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'info_tools.dart';

import 'package:wakelock_plus/wakelock_plus.dart';

import 'conversation.dart';
import 'local_llm.dart';
import 'log.dart';
import 'memory.dart';
import 'model_files.dart';
import 'settings.dart';
import 'ui/chat_screen.dart';
import 'orb_mode.dart';
import 'proactive.dart';
import 'ui/orb_panel.dart';
import 'voice.dart';
import 'wake_word.dart';

const jarvisCyan = Color(0xFF29D3FF);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const JarvisApp());
}

class JarvisApp extends StatelessWidget {
  const JarvisApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Jarvis',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: jarvisCyan,
          brightness: Brightness.dark,
          surface: const Color(0xFF0A0F14),
        ),
        scaffoldBackgroundColor: const Color(0xFF05080B),
        useMaterial3: true,
      ),
      home: const BootScreen(),
    );
  }
}

/// Unpacks models and starts the voice engine, then hands over to chat.
class BootScreen extends StatefulWidget {
  const BootScreen({super.key});
  @override
  State<BootScreen> createState() => _BootScreenState();
}

class _BootScreenState extends State<BootScreen> {
  String _status = 'Starting…';
  String? _error;

  @override
  void initState() {
    super.initState();
    // Cold start as the assistant over another app: show only the orb.
    OrbMode.peek().then((m) {
      if (m == 'overlay') OrbMode.overlay.value = true;
    });
    _boot();
  }

  Future<void> _boot() async {
    try {
      final store = SettingsStore();
      await store.load();
      if (store.s.keepScreenOn) WakelockPlus.enable();
      if (store.s.toolInfo) unawaited(UserPlace.refresh());
      await ModelFiles.ensure(
        onProgress: (p) => mounted ? setState(() => _status = p) : null,
      );
      setState(() => _status = 'Loading voice models…');
      final sw = Stopwatch()..start();
      final voice = VoiceEngine(store.s);
      await voice.init();
      log('Voice engine ready in ${sw.elapsedMilliseconds}ms');
      WakeWord(voice).attach();
      final llmErr = await localLlmBootError();
      if (llmErr != null) log('On-device LLM unavailable: $llmErr');
      final convo = Conversation(store, voice);
      await convo.load();
      await Memory.instance.load();
      await Proactive(store, voice, convo).attach();
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => ChatScreen(store: store, voice: voice, convo: convo),
        ),
      );
    } catch (e, st) {
      log('Boot failed: $e\n$st');
      setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: OrbMode.overlay,
      builder: (_, orb, _) => orb ? _orbBoot() : _fullBoot(),
    );
  }

  Widget _orbBoot() => Scaffold(
    backgroundColor: Colors.black26,
    body: Align(
      alignment: Alignment.bottomCenter,
      child: OrbPanel(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 56,
              height: 56,
              child: CircularProgressIndicator(color: jarvisCyan),
            ),
            const SizedBox(height: 12),
            Text(
              _error == null ? 'Waking up Jarvis…' : 'Startup failed: $_error',
              style: const TextStyle(color: Colors.white70),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _fullBoot() {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'J.A.R.V.I.S.',
                style: TextStyle(
                  fontSize: 28,
                  letterSpacing: 6,
                  color: jarvisCyan,
                ),
              ),
              const SizedBox(height: 24),
              if (_error == null) ...[
                const CircularProgressIndicator(color: jarvisCyan),
                const SizedBox(height: 16),
                Text(_status, style: const TextStyle(color: Colors.white70)),
              ] else
                SelectableText(
                  'Startup failed:\n$_error',
                  style: const TextStyle(color: Colors.redAccent),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
