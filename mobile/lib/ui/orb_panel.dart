// Same theme system as the rest of the app (see chat_screen.dart).
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../main.dart' show jarvisCyan;

/// The floating card at the bottom of the screen in orb mode.
class OrbPanel extends StatelessWidget {
  const OrbPanel({super.key, required this.child, this.onExpand});
  final Widget child;

  /// Open the full Jarvis app instead.
  final VoidCallback? onExpand;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
        decoration: BoxDecoration(
          color: const Color(0xF20A0F14),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: jarvisCyan.withValues(alpha: 0.35)),
          boxShadow: [
            BoxShadow(
              color: jarvisCyan.withValues(alpha: 0.25),
              blurRadius: 24,
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Text(
                  'J.A.R.V.I.S.',
                  style: TextStyle(
                    letterSpacing: 3,
                    color: jarvisCyan,
                    fontSize: 12,
                  ),
                ),
                const Spacer(),
                if (onExpand != null)
                  IconButton(
                    tooltip: 'Open Jarvis',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.open_in_full, size: 18),
                    onPressed: onExpand,
                  ),
              ],
            ),
            Padding(padding: const EdgeInsets.only(right: 8), child: child),
          ],
        ),
      ),
    );
  }
}
