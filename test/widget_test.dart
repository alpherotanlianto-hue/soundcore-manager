import 'package:anker_recorder/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('app boots to home shell', (tester) async {
    await tester.pumpWidget(const SoundcoreManagerApp());
    // Primary tab is Home with recording history while idle.
    expect(find.text('Home'), findsOneWidget);
    // The Home screen also has a "Device" recordings tab.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('nav-device')),
        matching: find.text('Device'),
      ),
      findsOneWidget,
    );
    expect(find.text('Settings'), findsOneWidget);

    // The bar floats clear of the screen edges, and the page scrolls under it.
    final bar = tester.getRect(
      find.byKey(const ValueKey('bottom-navigation-bar')),
    );
    final screen = tester.getRect(find.byType(MaterialApp));
    expect(bar.left, greaterThan(screen.left));
    expect(bar.right, lessThan(screen.right));
    expect(bar.bottom, lessThan(screen.bottom));

    final active = find.byKey(const ValueKey('active-tab-indicator'));
    expect(
      find.descendant(of: active, matching: find.text('Home')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: active, matching: find.text('Settings')),
      findsOneWidget,
    );
  });
}
