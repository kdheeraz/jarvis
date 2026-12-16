import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Orb mode: Jarvis summoned over another app (assistant gesture or
/// "Hey Jarvis" from the background). The window is transparent, so only the
/// orb panel is drawn and the app underneath stays visible.
class OrbMode {
  static final overlay = ValueNotifier<bool>(false);
  static const _ch = MethodChannel('jarvis/assist');

  /// Launch reason not yet handled, without consuming it ("overlay"/"full").
  static Future<String?> peek() async {
    try {
      return await _ch.invokeMethod<String>('peek');
    } catch (_) {
      return null;
    }
  }

  /// Leave orb mode and return to the app underneath.
  static Future<void> dismiss() async {
    await _ch.invokeMethod('dismiss');
    // Switch back to the full UI only once we're out of sight.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    overlay.value = false;
  }
}
