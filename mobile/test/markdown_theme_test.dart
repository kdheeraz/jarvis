// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('markdown inherits the dark theme (no black text)', (t) async {
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
        home: const Scaffold(body: MarkdownBody(data: 'Hello **sir**')),
      ),
    );
    final rich = t.widgetList<RichText>(find.byType(RichText)).first;
    final color =
        rich.text.style?.color ??
        (rich.text as TextSpan).children!.first.style!.color!;
    expect(color.computeLuminance(), greaterThan(0.5));
  });
}
