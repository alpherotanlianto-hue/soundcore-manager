import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/widgets/formatted_answer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _bold = TextStyle(fontWeight: FontWeight.w700);
const _mark = TextStyle(backgroundColor: Color(0xFFFFFF00));

String _plain(String s) => TextSpan(
  children: answerSpans(s, bold: _bold, highlight: _mark),
).toPlainText();

void main() {
  test('bold and highlight lose their marks and get a style', () {
    final spans = answerSpans(
      'Pay **5%** by ==Friday== ok',
      bold: _bold,
      highlight: _mark,
    ).cast<TextSpan>();
    expect(_plain('Pay **5%** by ==Friday== ok'), 'Pay 5% by Friday ok');
    expect(spans[1].style, _bold);
    expect(spans[3].style, _mark);
  });

  test('marks can be nested', () {
    expect(_plain('==due **Friday**=='), 'due Friday');
  });

  test('marks without a partner stay as typed', () {
    for (final s in ['2 ** 3', 'a == b', '**open', 'x == y == z', '5 * 3 * 2']) {
      expect(_plain(s), s);
    }
  });

  testWidgets('headings and lists show without symbols at large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: SingleChildScrollView(
            child: FormattedAnswer(
              '## Open questions\n\n- **MH** asked about a long margin topic\n'
              '  - nested\n1. First\n\nPlain end',
              fontSize: 24,
            ),
          ),
        ),
      ),
    );
    expect(find.text('Open questions'), findsOneWidget);
    expect(find.text('MH asked about a long margin topic'), findsOneWidget);
    expect(find.text('•'), findsNWidgets(2));
    expect(find.text('1.'), findsOneWidget);
    expect(find.text('Plain end'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
