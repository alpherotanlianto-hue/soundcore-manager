// Draws the README screenshots with invented recordings:
//   flutter test tool/readme_screenshots.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/chat_service.dart';
import 'package:anker_recorder/ai/summary_service.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/state/action_inbox.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/actions_screen.dart';
import 'package:anker_recorder/ui/screens/recording_chat_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const _folder = 'docs/screenshots';
const _reference = RecordingReference(fileId: 1, path: 'sample.wav');

TranscriptSegment _said(int id, String speaker, int startMs, String text) {
  final words = text.split(' ');
  return TranscriptSegment(
    id: id,
    startMs: startMs,
    endMs: startMs + words.length * 300,
    speaker: speaker,
    text: text,
    words: [
      for (var i = 0; i < words.length; i++)
        TranscriptWord(
          text: words[i],
          startMs: startMs + i * 300,
          endMs: startMs + i * 300 + 280,
        ),
    ],
  );
}

final _segments = [
  _said(0, '1', 0, 'Thanks for joining. Let us plan the bakery opening.'),
  _said(
    1,
    '2',
    3200,
    'The ovens arrive on Monday, so we can start test baking on Tuesday.',
  ),
  _said(2, '1', 7600, 'Great. Can you send the menu to the printer by Friday?'),
  _said(
    3,
    '2',
    11200,
    'Yes, I will finish the prices tonight and send it on Thursday.',
  ),
];

final _recording = RecordingViewData(
  reference: _reference,
  path: _reference.path,
  title: 'Bakery opening plan',
  text: _segments.map((s) => s.text).join('\n'),
  segments: _segments,
  speakerNames: const {'1': 'Mia', '2': 'Leo'},
  recordedAt: DateTime(2027, 1, 13, 10, 30),
  summary: const RecordingSummary(
    title: 'Bakery opening plan',
    summary:
        'Mia and Leo planned the bakery opening: when the ovens arrive, when '
        'test baking starts and who gets the menu printed.',
    keyPoints: ['The ovens arrive on Monday', 'Test baking starts on Tuesday'],
    decisions: ['The menu goes to the printer this week'],
    actions: [],
    uncertainties: [],
    rejectedActions: [],
    template: SummaryTemplate.meeting,
  ),
);

class _Inbox extends ActionInbox {
  _Inbox()
    : super(
        config: () => const AiConfig(),
        source: (_) =>
            (segments: _segments, speakerNames: {}, recordedAt: null),
        store: ActionStore(inMemory: true),
      );

  static final _items = [
    ActionItem(
      id: 'a',
      recordingKey: _reference.key,
      title: 'Send the menu to the printer',
      evidence: 'send it on Thursday',
      owner: 'Leo',
      due: DateTime(2027, 1, 14),
    ),
    ActionItem(
      id: 'b',
      recordingKey: _reference.key,
      title: 'Receive the ovens',
      evidence: 'The ovens arrive on Monday',
      due: DateTime(2027, 1, 18, 9),
      hasTime: true,
      status: ActionStatus.open,
    ),
    ActionItem(
      id: 'c',
      recordingKey: _reference.key,
      title: 'Start test baking',
      evidence: 'we can start test baking on Tuesday',
      due: DateTime(2027, 1, 19),
      status: ActionStatus.open,
    ),
  ];

  @override
  List<ActionItem> withStatus(ActionStatus status) => [
    for (final item in _items)
      if (item.status == status) item,
  ];
}

class _Controller extends RecorderController {
  _Controller() : super(loadPersistedState: false);

  /// Called after the first frames, when the idle player has reported 0:00.
  void play() {
    playingPath = _reference.path;
    playingFileId = _reference.fileId;
    duration = const Duration(minutes: 12, seconds: 40);
    position = const Duration(milliseconds: 9800);
    isPlaying = true;
    notifyListeners();
  }

  final _inbox = _Inbox();

  @override
  ActionInbox get actionInbox => _inbox;

  @override
  RecordingViewData recordingView(RecordingReference reference) => _recording;

  @override
  RecordingReference referenceForKey(String key) => _reference;

  @override
  List<ChatMessage> chatHistoryFor(RecordingReference ref) => const [
    ChatMessage(role: 'user', content: 'What do I need to do this week?'),
    ChatMessage(
      role: 'assistant',
      content:
          '## This week\n'
          '- **Tonight:** finish the prices\n'
          '- **Thursday:** ==send the menu to the printer==\n\n'
          'The ovens arrive on Monday, and test baking starts on Tuesday.',
    ),
  ];
}

void main() {
  setUpAll(() async {
    final geist = FontLoader('Geist');
    for (final weight in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      geist.addFont(rootBundle.load('assets/fonts/Geist-$weight.ttf'));
    }
    await geist.load();
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  });

  final screens = <(String, Widget, String?)>[
    ('transcript', const RecordingDetailScreen(reference: _reference), null),
    (
      'summary',
      const RecordingDetailScreen(reference: _reference),
      'AI Summary',
    ),
    ('chat', const RecordingChatScreen(reference: _reference), null),
    ('todo', const ActionsScreen(), null),
  ];
  for (final (name, screen, tab) in screens) {
    testWidgets('screenshot: $name', (tester) async {
      tester.view.physicalSize = const Size(780, 1688);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final controller = _Controller();
      addTearDown(controller.dispose);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: controller,
          child: RepaintBoundary(
            key: boundary,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: AppTheme.light,
              home: screen,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      controller.play();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      if (tab != null) {
        await tester.tap(find.text(tab));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.runAsync(() async {
        final render =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await render.toImage(pixelRatio: 2);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(_folder).create(recursive: true);
        await File(
          '$_folder/$name.png',
        ).writeAsBytes(png!.buffer.asUint8List());
      });
    });
  }
}
