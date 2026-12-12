import 'package:flutter/foundation.dart';

/// In-app ring-buffer log, viewable from the admin screen.
class AppLog extends ChangeNotifier {
  AppLog._();
  static final AppLog I = AppLog._();

  final List<String> lines = [];
  static const _max = 500;

  void add(String msg) {
    final t = DateTime.now();
    final ts =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}.${(t.millisecond ~/ 10).toString().padLeft(2, '0')}';
    lines.add('$ts  $msg');
    if (lines.length > _max) lines.removeRange(0, lines.length - _max);
    debugPrint('[jarvis] $msg');
    notifyListeners();
  }

  void clear() {
    lines.clear();
    notifyListeners();
  }
}

void log(String msg) => AppLog.I.add(msg);
