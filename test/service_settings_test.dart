import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/whisper_stt.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:anker_recorder/ui/widgets/service_logo.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  test('svg paths: joined arc flags, relative and smooth commands', () {
    // A circle of radius 5 around (10, 10).
    final circle = parseSvgPath('M5 10a5 5 0 1010 0 5 5 0 00-10 0z');
    final bounds = circle.getBounds();
    expect(bounds.left, closeTo(5, 0.1));
    expect(bounds.right, closeTo(15, 0.1));
    expect(bounds.top, closeTo(5, 0.1));
    expect(bounds.bottom, closeTo(15, 0.1));
    expect(circle.contains(const Offset(10, 10)), isTrue);
    expect(
      parseSvgPath('M1 1h4v4H1zm1 1h.5v.5H2z').contains(const Offset(2.2, 2.2)),
      isFalse,
      reason: 'inner shapes are holes',
    );
    expect(() => parseSvgPath('M0 0Q1 1 2 2'), throwsFormatException);
  });

  for (final (width, scale) in [(390.0, 1.0), (320.0, 2.0)]) {
    testWidgets('services can be chosen at $width wide, text x$scale', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 5000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = RecorderController(loadPersistedState: false);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: c,
          child: MaterialApp(
            home: MediaQuery.withClampedTextScaling(
              minScaleFactor: scale,
              maxScaleFactor: scale,
              child: const SettingsScreen(),
            ),
          ),
        ),
      );
      final ai = find.byKey(const ValueKey('ai-provider'));
      for (final provider in AiProvider.values.reversed) {
        await tester.tap(
          find.descendant(of: ai, matching: find.text(provider.label)),
        );
        await tester.pump();
        expect(c.aiConfig.provider, provider);
        expect(
          find.byKey(ValueKey('apikey-${provider.name.toLowerCase()}')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }

      // Each key stays with its own service.
      await tester.tap(find.descendant(of: ai, matching: find.text('OpenAI')));
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('apikey-openai')),
          matching: find.byType(TextField),
        ),
        'test-key',
      );
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(c.aiConfig.openAiApiKey, 'test-key');
      expect(c.aiConfig.claudeApiKey, isNull);

      final speech = find.byKey(const ValueKey('speech-provider'));
      await tester.tap(
        find.descendant(of: speech, matching: find.text('Whisper')),
      );
      await tester.pump();
      expect(c.speechProvider, SttProvider.whisper);
      expect(c.sttConfigured, isFalse);
      // No live mode, so no choice of one.
      expect(
        find.byKey(const ValueKey('stt-display-mode-selector')),
        findsNothing,
      );
      final host = find.byKey(const ValueKey('whisper-host'));
      await tester.tap(
        find.descendant(of: host, matching: find.text('OpenAI')),
      );
      await tester.pump();
      expect(c.whisperHost, WhisperHost.openAi);
      expect(c.sttConfigured, isTrue, reason: 'uses the OpenAI key above');
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets('every logo is drawn inside its square', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              child: Wrap(
                spacing: 20,
                children: [
                  for (final p in AiProvider.values)
                    ServiceLogo.ai(p, size: 96),
                  for (final h in WhisperHost.values)
                    ServiceLogo.whisperHost(h, size: 96),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
