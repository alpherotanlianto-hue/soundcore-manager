import 'package:anker_recorder/ai/chat_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _ChatController extends RecorderController {
  _ChatController() : super(loadPersistedState: false);

  bool fail = true;

  @override
  Future<void> sendChatMessage(RecordingReference ref, String question) async {
    if (fail) throw const ChatException('Could not reach DeepSeek.');
  }
}

void main() {
  testWidgets('a failed question keeps its text and the reason', (
    tester,
  ) async {
    final c = _ChatController();
    addTearDown(c.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: c,
        child: MaterialApp(
          theme: AppTheme.light,
          home: const RecordingChatScreen(
            reference: RecordingReference(fileId: 1),
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'Why?');
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    // Longer than a snack bar stays up.
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('Could not reach DeepSeek.'), findsOneWidget);
    expect(find.text('Why?'), findsOneWidget);

    c.fail = false;
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Could not reach DeepSeek.'), findsNothing);
  });
}
