// Cold start as the assistant: saved history must not show in the orb panel.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/agent.dart';
import 'package:jarvis_mobile/conversation.dart';
import 'package:jarvis_mobile/orb_mode.dart';
import 'package:jarvis_mobile/settings.dart';
import 'package:jarvis_mobile/ui/chat_screen.dart';
import 'package:jarvis_mobile/voice.dart';

void main() {
  testWidgets('orb opens empty, then shows only the new exchange', (t) async {
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('jarvis/assist'),
      (_) async => null,
    );
    final store = SettingsStore()..s.apiKey = 'x';
    final voice = VoiceEngine(store.s);
    final convo = Conversation(store, voice)
      ..messages.addAll([
        ChatMessage('user', 'old question'),
        ChatMessage('assistant', 'old answer'),
      ]);
    OrbMode.overlay.value = true; // as the boot screen does
    addTearDown(() => OrbMode.overlay.value = false);
    await t.pumpWidget(
      MaterialApp(
        home: ChatScreen(store: store, voice: voice, convo: convo),
      ),
    );
    expect(find.text('old question'), findsNothing);
    expect(find.text('old answer'), findsNothing);

    convo.messages.add(ChatMessage('user', 'new question'));
    OrbMode.overlay.value = false;
    OrbMode.overlay.value = true;
    await t.pump();
    expect(find.text('new question'), findsOneWidget);
    expect(find.text('old answer'), findsNothing);
  });
}
