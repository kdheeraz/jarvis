# Jarvis — Android

Personal-use APK. Speech runs **on the phone**; the brain is **Ollama** (cloud or your LAN).

| Piece | Where | What |
|---|---|---|
| VAD | on-device | Silero (sherpa-onnx) |
| STT | on-device | Moonshine tiny int8 (sherpa-onnx) |
| TTS | on-device | Jarvis **medium** Piper voice (`jgkawell/jarvis`, en-GB, length_scale 1.15) |
| LLM | remote | Ollama `/api/chat` with tool calling — key set in the in-app **Admin** screen |
| Tools | on-device | calculator, datetime, web_search (DuckDuckGo) |

> **sherpa_onnx is pinned to 1.13.8.** 2.x removed the built-in espeak front end, so Piper voices fail there.

## Build

```bash
export PATH=$HOME/development/flutter/bin:$PATH
export JAVA_HOME=/opt/homebrew/opt/openjdk@17 ANDROID_HOME=$HOME/Library/Android/sdk
export JAVA_TOOL_OPTIONS=-Djava.net.preferIPv4Stack=true   # this Mac's IPv6 route is broken

tool/fetch_models.sh            # once: rebuilds assets/models/ (gitignored, ~180MB)
flutter build apk --release --target-platform android-arm64
# → build/app/outputs/flutter-apk/app-release.apk
```

## Install

- USB: enable Developer options → USB debugging, then `~/Library/Android/sdk/platform-tools/adb install -r build/app/outputs/flutter-apk/app-release.apk`
- Or copy the APK to the phone and open it (allow "install unknown apps" for your file manager).

First launch unpacks the models (~10 s), then opens Admin to ask for your Ollama key.

## Layout

- `lib/agent.dart` — Ollama streaming client + tool loop
- `lib/voice.dart` — mic → VAD → STT, TTS queue, barge-in
- `lib/tts_worker.dart` — Piper synthesis on a background isolate
- `lib/speech_text.dart` — markdown stripping + sentence chunking for TTS
- `lib/ui/admin_screen.dart` — keys, model, prompt, tools, voice tuning, maintenance
- `android/.../MainActivity.kt` — AudioTrack player (voice-comm usage for AEC, 40 ms slices for instant flush)
