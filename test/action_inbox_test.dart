import 'dart:async';

import 'package:anker_recorder/ai/action_service.dart';
import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/export/calendar_service.dart';
import 'package:anker_recorder/state/action_inbox.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:device_calendar/device_calendar.dart' show Calendar;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'support/roboto.dart';

class _Finder extends ActionService {
  List<FoundAction> result = const [];
  Object? error;
  Completer<void>? gate;
  final texts = <String>[];

  @override
  Future<List<FoundAction>> find({
    required AiConfig config,
    required List<TranscriptSegment> segments,
    Map<String, String> speakerNames = const {},
    DateTime? recordedAt,
  }) async {
    texts.add(segments.map((s) => s.text).join());
    await gate?.future;
    if (error != null) throw error!;
    return result;
  }
}

class _Calendar extends CalendarService {
  final saved = <(ActionItem, String)>[];
  bool fail = false;

  @override
  Future<bool> requestAccess() async => true;

  @override
  Future<List<Calendar>> writableCalendars() async => [
    Calendar(id: 'c1', name: 'Personal'),
  ];

  @override
  Future<String> save(ActionItem item, String calendarId) async {
    if (fail) throw const CalendarException('no');
    saved.add((item, calendarId));
    return item.eventId ?? 'event-${saved.length}';
  }
}

class _Store extends ActionStore {
  _Store() : super(inMemory: true);
  Map<String, dynamic> data = const {};

  @override
  Future<Map<String, dynamic>> load() async => data;

  @override
  Future<void> save(Map<String, dynamic> json) async => data = json;
}

FoundAction _found(String title, {DateTime? due, bool hasTime = false}) =>
    FoundAction(
      title: title,
      evidence: 'quote for $title',
      due: due,
      hasTime: hasTime,
    );

void main() {
  late _Finder finder;
  late _Calendar calendar;
  late _Store store;
  late Map<String, String> texts;
  late List<int> notified;

  ActionInbox create() => ActionInbox(
    config: () => const AiConfig(claudeApiKey: 'k'),
    source: (key) => (
      segments: [
        if (texts[key] != null)
          TranscriptSegment(
            id: 0,
            startMs: 0,
            endMs: 0,
            speaker: '',
            text: texts[key]!,
          ),
      ],
      speakerNames: const {},
      recordedAt: null,
    ),
    service: finder,
    calendar: calendar,
    store: store,
    onFound: (waiting) => notified.add(waiting.length),
  );

  setUp(() {
    finder = _Finder();
    calendar = _Calendar();
    store = _Store();
    texts = {'file:1': 'one', 'file:2': 'two'};
    notified = [];
  });

  List<String> titles(ActionInbox inbox, ActionStatus status) => [
    for (final item in inbox.withStatus(status)) item.title,
  ];

  test('an unchanged transcript is sent to the AI only once', () async {
    final inbox = create();
    finder.result = [_found('A')];
    await inbox.scan('file:1');
    await inbox.scan('file:1');
    expect(finder.texts, ['one']);
    expect(notified, [1]);
    texts['file:1'] = 'one, longer';
    await inbox.scan('file:1');
    expect(finder.texts, ['one', 'one, longer']);
    expect(titles(inbox, ActionStatus.suggested), ['A']);
  });

  test('scanning again keeps reviewed items and does not repeat them', () async {
    final inbox = create();
    finder.result = [_found('Keep'), _found('Skip'), _found('Old')];
    await inbox.scan('file:1');
    final [keep, skip, _] = inbox.withStatus(ActionStatus.suggested);
    await inbox.accept(keep, toCalendar: false);
    await inbox.setStatus(skip.id, ActionStatus.skipped);
    finder.result = [_found('keep!'), _found('Skip'), _found('New')];
    await inbox.scan('file:1', manual: true);
    expect(titles(inbox, ActionStatus.open), ['Keep']);
    expect(titles(inbox, ActionStatus.suggested), ['New']);
    // Only the first scan was automatic.
    expect(notified, [3]);
  });

  test('a transcript that changes during a scan is scanned again', () async {
    final inbox = create();
    finder.gate = Completer();
    final scan = inbox.scan('file:1');
    await pumpEventQueue();
    texts['file:1'] = 'newer';
    unawaited(inbox.scan('file:1'));
    finder.gate!.complete();
    await scan;
    expect(finder.texts, ['one', 'newer']);
    expect(inbox.scansLeft, 0);
  });

  test('a failed automatic scan is retried after a restart', () async {
    final inbox = create();
    finder.error = const AiException('offline');
    await inbox.scan('file:1');
    await inbox.scan('file:2');
    expect(finder.texts, ['one', 'two']);
    expect(inbox.errorFor('file:1'), 'offline');
    expect(inbox.isBusy, isFalse);

    finder
      ..error = null
      ..result = [_found('A')]
      ..texts.clear();
    final restarted = create();
    await restarted.load();
    restarted.resume();
    await pumpEventQueue();
    expect(finder.texts, ['one', 'two']);
    expect(restarted.scansLeft, 0);
    expect(titles(restarted, ActionStatus.suggested), ['A', 'A']);
  });

  test('items and the chosen calendar survive a restart', () async {
    final inbox = create();
    finder.result = [_found('A', due: DateTime(2030, 1, 2, 15), hasTime: true)];
    await inbox.scan('file:1');
    await inbox.chooseCalendar('c1', 'Personal');
    await inbox.accept(
      inbox.withStatus(ActionStatus.suggested).single,
      toCalendar: true,
    );
    final restarted = create();
    await restarted.load();
    final item = restarted.withStatus(ActionStatus.open).single;
    expect(item.due, DateTime(2030, 1, 2, 15));
    expect(item.hasTime, isTrue);
    expect((item.calendarId, item.eventId), ('c1', 'event-1'));
    expect(restarted.calendarName, 'Personal');
    expect(restarted.isScanned('file:1'), isTrue);
  });

  test('nothing is accepted when the calendar refuses the event', () async {
    final inbox = create();
    finder.result = [_found('A', due: DateTime(2030))];
    await inbox.scan('file:1');
    await inbox.chooseCalendar('c1', 'Personal');
    final item = inbox.withStatus(ActionStatus.suggested).single;
    calendar.fail = true;
    await expectLater(
      inbox.accept(item, toCalendar: true),
      throwsA(isA<CalendarException>()),
    );
    expect(titles(inbox, ActionStatus.suggested), ['A']);
    calendar.fail = false;
    // Two quick taps add one event.
    await Future.wait([
      inbox.accept(item, toCalendar: true),
      inbox.accept(item, toCalendar: true),
    ]);
    expect(calendar.saved, hasLength(1));
  });

  test('deleting a recording keeps accepted to-dos; renaming moves all', () async {
    final inbox = create();
    finder.result = [_found('Keep'), _found('Drop')];
    await inbox.scan('file:1');
    await inbox.accept(
      inbox.withStatus(ActionStatus.suggested).first,
      toCalendar: false,
    );
    await inbox.recordingRenamed('file:1', 'path:/x');
    expect(inbox.forRecording('path:/x'), hasLength(2));
    expect(inbox.isScanned('path:/x'), isTrue);
    await inbox.recordingDeleted('path:/x');
    expect(titles(inbox, ActionStatus.open), ['Keep']);
    expect(inbox.withStatus(ActionStatus.suggested), isEmpty);
  });

  group('To-do tab', () {
    setUpAll(loadRoboto);

    Future<RecorderController> open(
      WidgetTester tester,
      List<FoundAction> found, {
      double scale = 1,
    }) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = RecorderController(
        loadPersistedState: false,
        actionService: finder..result = found,
        calendarService: calendar,
      );
      addTearDown(c.dispose);
      c.rememberTranscript('/tmp/100.wav', 'Some transcript');
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: c,
          child: MaterialApp(
            theme: AppTheme.light,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: const AppShell(),
          ),
        ),
      );
      await c.actionInbox.scan('file:100', manual: true);
      await tester.tap(find.byKey(const ValueKey('nav-actions')));
      await tester.pumpAndSettle();
      return c;
    }

    testWidgets('adds a dated item to the chosen calendar', (tester) async {
      final c = await open(tester, [
        _found('Meet Ana', due: DateTime(2090, 1, 2, 15), hasTime: true),
      ]);
      expect(find.text('Mon 2 Jan 2090, 3:00 PM'), findsOneWidget);
      await tester.tap(find.text('Add to calendar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Personal'));
      await tester.pumpAndSettle();
      expect(calendar.saved.single.$2, 'c1');
      expect(find.text('Added to Personal'), findsOneWidget);
      expect(find.textContaining('in calendar'), findsOneWidget);
      await tester.tap(find.byType(Checkbox));
      await tester.pumpAndSettle();
      expect(c.actionInbox.withStatus(ActionStatus.done), hasLength(1));
    });

    testWidgets('a past or undated item only goes to the list', (tester) async {
      final c = await open(tester, [
        _found('Old', due: DateTime(2020)),
        _found('Undated'),
      ]);
      expect(find.text('Add to calendar'), findsNothing);
      await tester.tap(find.text('Add to list').first);
      await tester.pumpAndSettle();
      expect(calendar.saved, isEmpty);
      expect(c.actionInbox.withStatus(ActionStatus.open), hasLength(1));
    });

    testWidgets('edits a title, and Skip can be undone', (tester) async {
      final c = await open(tester, [_found('Tyop')]);
      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(c.actionInbox.withStatus(ActionStatus.suggested), isEmpty);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('action-title')),
        'Typo',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('save-action')));
      await tester.pumpAndSettle();
      expect(c.actionInbox.withStatus(ActionStatus.open).single.title, 'Typo');
      await tester.tap(find.text('Typo'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('delete-action')));
      await tester.pumpAndSettle();
      expect(find.text('Typo'), findsNothing);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(c.actionInbox.withStatus(ActionStatus.open), hasLength(1));
    });

    testWidgets('fits a narrow phone with large text', (tester) async {
      await open(tester, [
        _found(
          'A fairly long to-do title that needs more than one line',
          due: DateTime(2090, 1, 2, 15),
          hasTime: true,
        ),
      ], scale: 2);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(find.text('Update the calendar event'), findsNothing);
      expect(find.byKey(const ValueKey('action-title')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
