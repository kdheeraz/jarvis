// One theme system: flutter_markdown_plus reads Theme from flutter/material,
// so the app must use it too (material_ui's Theme is invisible to it — that
// is what made replies render black).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../agent.dart';
import '../conversation.dart';
import '../main.dart' show jarvisCyan;
import '../phone_tools.dart';
import '../settings.dart';
import '../voice.dart';
import 'admin_screen.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.store,
    required this.voice,
    required this.convo,
  });
  final SettingsStore store;
  final VoiceEngine voice;
  final Conversation convo;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  final _input = TextEditingController();
  final _scroll = ScrollController();

  DateTime? _pttPressedAt;

  @override
  void initState() {
    super.initState();
    widget.voice.onEngineFallback = (m) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
      }
    };
    WidgetsBinding.instance.addObserver(this);
    widget.convo.addListener(_onChange);
    if (widget.store.s.apiKey.isEmpty && widget.store.s.needsKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openAdmin());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.convo.removeListener(_onChange);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState st) {
    if (st == AppLifecycleState.resumed) {
      widget.voice.resumeInput();
    } else if (st == AppLifecycleState.paused ||
        st == AppLifecycleState.hidden) {
      widget.voice.suspendInput();
    }
  }

  void _onChange() {
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _openAdmin() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AdminScreen(
          store: widget.store,
          voice: widget.voice,
          convo: widget.convo,
        ),
      ),
    );
    setState(() {});
  }

  Future<void> _toggleVoice() async {
    final v = widget.voice;
    if (v.state.value == VoiceState.off) {
      final ok = await v.startListening();
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Microphone permission is required for voice.'),
          ),
        );
      }
    } else {
      widget.convo.stop();
      await v.stopListening();
    }
  }

  void _send() {
    final t = _input.text;
    _input.clear();
    widget.convo.send(t);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.convo;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        title: const Text(
          'J.A.R.V.I.S.',
          style: TextStyle(letterSpacing: 4, color: jarvisCyan),
        ),
        actions: [
          IconButton(
            tooltip: 'Admin',
            icon: const Icon(Icons.admin_panel_settings_outlined),
            onPressed: _openAdmin,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: c.messages.isEmpty
                ? const Center(
                    child: Text(
                      'Tap the orb and talk, or type below.',
                      style: TextStyle(color: Colors.white38),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                    itemCount: c.messages.length,
                    itemBuilder: (_, i) => _Bubble(c.messages[i]),
                  ),
          ),
          if (c.activeTool != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Chip(
                avatar: const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                label: Text('using ${c.activeTool}…'),
              ),
            ),
          if (c.lastError != null)
            Container(
              width: double.infinity,
              color: Colors.red.withValues(alpha: 0.15),
              padding: const EdgeInsets.all(8),
              child: Text(
                c.lastError!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ),
          ValueListenableBuilder<PendingAction?>(
            valueListenable: Pending.action,
            builder: (_, p, _) => p == null
                ? const SizedBox.shrink()
                : Container(
                    margin: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                    padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.12),
                      border: Border.all(
                        color: Colors.amber.withValues(alpha: 0.6),
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.help_outline,
                          color: Colors.amber,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${p.summary}?',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              widget.convo.confirmPending(yes: false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () =>
                              widget.convo.confirmPending(yes: true),
                          child: const Text('Confirm'),
                        ),
                      ],
                    ),
                  ),
          ),
          _VoiceBar(
            voice: widget.voice,
            onTap: _toggleVoice,
            onPttDown: () async {
              _pttPressedAt = DateTime.now();
              final ok = await widget.voice.pttDown();
              if (!ok && context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Microphone permission is required for voice.',
                    ),
                  ),
                );
              }
            },
            onPttUp: () {
              final held = _pttPressedAt == null
                  ? 1000
                  : DateTime.now().difference(_pttPressedAt!).inMilliseconds;
              widget.voice.pttUp();
              if (held < 350 && context.mounted) {
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(
                    const SnackBar(
                      duration: Duration(seconds: 2),
                      content: Text(
                        'Push-to-talk: hold the orb while you speak, '
                        'release to send.',
                      ),
                    ),
                  );
              }
            },
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: const InputDecoration(
                        hintText: 'Message Jarvis',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  c.busy
                      ? IconButton(
                          tooltip: 'Stop',
                          icon: const Icon(Icons.stop_circle_outlined),
                          onPressed: c.stop,
                        )
                      : IconButton(
                          tooltip: 'Send',
                          icon: const Icon(Icons.send, color: jarvisCyan),
                          onPressed: _send,
                        ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Explicit dark styling for replies so nothing falls back to black text.
MarkdownStyleSheet _mdStyle(BuildContext context) {
  const body = TextStyle(color: Color(0xFFE6EDF3), fontSize: 15, height: 1.4);
  final head = body.copyWith(fontWeight: FontWeight.w600, color: Colors.white);
  return MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
    p: body,
    listBullet: body,
    strong: const TextStyle(fontWeight: FontWeight.w700, color: Colors.white),
    em: const TextStyle(fontStyle: FontStyle.italic),
    h1: head.copyWith(fontSize: 20),
    h2: head.copyWith(fontSize: 18),
    h3: head.copyWith(fontSize: 16),
    a: const TextStyle(color: jarvisCyan, decoration: TextDecoration.underline),
    code: const TextStyle(
      fontFamily: 'monospace',
      fontSize: 13,
      color: Color(0xFF9EE7FF),
      backgroundColor: Color(0x22FFFFFF),
    ),
    codeblockDecoration: BoxDecoration(
      color: const Color(0xFF0D1620),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: Colors.white12),
    ),
    blockquote: body.copyWith(color: Colors.white70),
    blockquoteDecoration: const BoxDecoration(
      border: Border(left: BorderSide(color: jarvisCyan, width: 3)),
    ),
    tableHead: head,
    tableBody: body,
    tableBorder: TableBorder.all(color: Colors.white24),
    horizontalRuleDecoration: const BoxDecoration(
      border: Border(top: BorderSide(color: Colors.white24)),
    ),
  );
}

class _Bubble extends StatelessWidget {
  const _Bubble(this.m);
  final ChatMessage m;

  @override
  Widget build(BuildContext context) {
    final user = m.role == 'user';
    return Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.85,
        ),
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: user
              ? jarvisCyan.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(12),
          border: user
              ? null
              : Border.all(color: jarvisCyan.withValues(alpha: 0.25)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (m.tools.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '🔧 ${m.tools.join(', ')}',
                  style: const TextStyle(fontSize: 11, color: Colors.white54),
                ),
              ),
            user
                ? SelectableText(
                    m.content,
                    style: const TextStyle(color: Colors.white, fontSize: 15),
                  )
                : (m.content.isEmpty
                      ? const Text('…', style: TextStyle(color: Colors.white54))
                      : MarkdownBody(
                          data: m.content,
                          selectable: true,
                          styleSheet: _mdStyle(context),
                        )),
          ],
        ),
      ),
    );
  }
}

/// The orb: tap to start/stop hands-free voice. Shows state + mic level.
class _VoiceBar extends StatelessWidget {
  const _VoiceBar({
    required this.voice,
    required this.onTap,
    required this.onPttDown,
    required this.onPttUp,
  });
  final VoiceEngine voice;
  final VoidCallback onTap;
  final VoidCallback onPttDown;
  final VoidCallback onPttUp;

  static const _labels = {
    VoiceState.off: 'Voice off — tap to talk',
    VoiceState.listening: 'Listening…',
    VoiceState.thinking: 'Thinking… (talk to interrupt)',
    VoiceState.speaking: 'Speaking — talk to interrupt',
  };

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<VoiceState>(
      valueListenable: voice.state,
      builder: (_, st, _) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            Listener(
              // Push-to-talk: hold the orb. Hands-free: tap to toggle.
              onPointerDown: voice.ptt ? (_) => onPttDown() : null,
              onPointerUp: voice.ptt ? (_) => onPttUp() : null,
              onPointerCancel: voice.ptt ? (_) => onPttUp() : null,
              child: GestureDetector(
                onTap: voice.ptt ? null : onTap,
                child: ValueListenableBuilder<double>(
                  valueListenable: voice.level,
                  builder: (_, lvl, _) {
                    final on = st != VoiceState.off;
                    final glow = on ? 8 + 40 * lvl.clamp(0, 1) : 0.0;
                    final color = switch (st) {
                      VoiceState.off => Colors.white24,
                      VoiceState.listening => jarvisCyan,
                      VoiceState.thinking => Colors.amber,
                      VoiceState.speaking => Colors.lightGreenAccent,
                    };
                    return AnimatedContainer(
                      duration: const Duration(milliseconds: 80),
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: color.withValues(alpha: on ? 0.25 : 0.1),
                        border: Border.all(color: color, width: 2),
                        boxShadow: [
                          BoxShadow(
                            color: color.withValues(alpha: 0.6),
                            blurRadius: glow.toDouble(),
                          ),
                        ],
                      ),
                      child: Icon(
                        on ? Icons.graphic_eq : Icons.mic_none,
                        color: color,
                        size: 32,
                      ),
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              voice.ptt
                  ? switch (st) {
                      VoiceState.off => 'Hold the orb to talk',
                      VoiceState.listening => 'Listening — release to send',
                      VoiceState.thinking => 'Thinking… (hold to interrupt)',
                      VoiceState.speaking => 'Speaking — hold to interrupt',
                    }
                  : _labels[st]!,
              style: const TextStyle(fontSize: 12, color: Colors.white60),
            ),
            ValueListenableBuilder<String>(
              valueListenable: voice.partial,
              builder: (_, p, _) => st == VoiceState.listening && p.isNotEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(24, 4, 24, 0),
                      child: Text(
                        '“$p”',
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: jarvisCyan,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }
}
