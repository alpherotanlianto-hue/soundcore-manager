import 'package:flutter/material.dart';

import '../../theme/app_theme.dart';

final _inline = RegExp(r'\*\*(?=\S)(.+?)(?<=\S)\*\*|==(?=\S)(.+?)(?<=\S)==');
final _heading = RegExp(r'^#{1,6}\s+(.+)$');
final _bullet = RegExp(r'^(\s*)[-*•]\s+(.+)$');
final _numbered = RegExp(r'^(\s*)(\d{1,3}[.)])\s+(.+)$');

/// Turns `**bold**` and `==highlight==` into styled spans. Markers without a
/// partner stay as they were typed.
List<InlineSpan> answerSpans(
  String text, {
  required TextStyle bold,
  required TextStyle highlight,
}) {
  final spans = <InlineSpan>[];
  var end = 0;
  for (final m in _inline.allMatches(text)) {
    if (m.start > end) spans.add(TextSpan(text: text.substring(end, m.start)));
    final isBold = m[1] != null;
    spans.add(
      TextSpan(
        style: isBold ? bold : highlight,
        // One may sit inside the other.
        children: answerSpans(
          (m[1] ?? m[2])!,
          bold: bold,
          highlight: highlight,
        ),
      ),
    );
    end = m.end;
  }
  if (end < text.length) spans.add(TextSpan(text: text.substring(end)));
  return spans;
}

/// An AI answer with the few marks the chat asks for: `## heading`, lists,
/// `**bold**` and `==highlight==`.
class FormattedAnswer extends StatelessWidget {
  const FormattedAnswer(this.text, {super.key, required this.fontSize});

  final String text;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final body = TextStyle(
      color: AppColors.textPrimary,
      fontSize: fontSize,
      height: 1.5,
    );
    const bold = TextStyle(fontWeight: FontWeight.w700);
    final highlight = TextStyle(
      fontWeight: FontWeight.w600,
      backgroundColor: AppColors.amber.withValues(alpha: 0.24),
    );
    Widget line(String value, TextStyle style) => Text.rich(
      TextSpan(
        children: answerSpans(value, bold: bold, highlight: highlight),
      ),
      style: style,
    );

    final children = <Widget>[];
    var gap = 0.0;
    void add(Widget child, double space) {
      if (children.isNotEmpty) {
        children.add(SizedBox(height: gap > space ? gap : space));
      }
      children.add(child);
      gap = 0;
    }

    for (final raw in text.split('\n')) {
      final value = raw.trimRight();
      if (value.isEmpty) {
        gap = fontSize * 0.8;
        continue;
      }
      final heading = _heading.firstMatch(value);
      if (heading != null) {
        add(
          line(
            heading[1]!,
            body.copyWith(
              fontSize: fontSize * 1.12,
              fontWeight: FontWeight.w700,
              height: 1.3,
            ),
          ),
          fontSize * 0.8,
        );
        continue;
      }
      final bullet = _bullet.firstMatch(value);
      final number = bullet == null ? _numbered.firstMatch(value) : null;
      if (bullet != null || number != null) {
        final indent = (bullet ?? number)![1]!.length;
        add(
          Padding(
            padding: EdgeInsets.only(left: indent >= 2 ? fontSize : 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  bullet != null ? '•' : number![2]!,
                  style: body.copyWith(color: AppColors.textSecondary),
                ),
                SizedBox(width: fontSize * 0.6),
                Expanded(child: line(bullet?[2] ?? number![3]!, body)),
              ],
            ),
          ),
          fontSize * 0.35,
        );
        continue;
      }
      add(line(value, body), 0);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}
