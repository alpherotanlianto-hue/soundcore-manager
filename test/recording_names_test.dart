import 'dart:async';

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/name_service.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/export/calendar_service.dart';
import 'package:anker_recorder/state/action_inbox.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/recording_names.dart';
import 'package:device_calendar/device_calendar.dart';
import 'package:flutter_test/flutter_test.dart';

class _Namer extends NameService {
  String? result = 'Contract with Rachel';
  Object? error;
  int calls = 0;
  Completer<void>? gate;

  @override
  Future<String?> suggest({
    required AiConfig config,
    required List<TranscriptSegment> segments,
    Map<String, String> speakerNames = const {},
  }) async {
    calls++;
    await gate?.future;
    if (error != null) throw error!;
    return result;
  }
}

class _Calendar extends CalendarService {
  String? event;

  @override
  Future<bool> hasAccess() async => true;

  @override
  Future<String?> eventAt(DateTime start, DateTime end) async => event;
}

class _Store extends ActionStore {
  _Store() : super(inMemory: true);
  Map<String, dynamic> data = const {};

  @override
  Future<Map<String, dynamic>> load() async => data;

  @override
  Future<void> save(Map<String, dynamic> json) async =>
      data = {'names': Map.of(json['names'] as Map)};
}

Event _event(
  String title,
  String from,
  String to, {
  bool allDay = false,
  EventStatus status = EventStatus.Confirmed,
}) => Event(
  '1',
  title: title,
  start: TZDateTime.parse(UTC, '2026-12-28T$from:00Z'),
  end: TZDateTime.parse(UTC, '2026-12-28T$to:00Z'),
  allDay: allDay,
  status: status,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('calendar match', () {
    String? pick(List<Event> events, String from, String to) =>
        CalendarService.pickEvent(
          events,
          DateTime.parse('2026-12-28T$from:00Z'),
          DateTime.parse('2026-12-28T$to:00Z'),
        )?.title;

    final sync = _event('Weekly sync', '10:00', '11:00');

    test('covers recording during, a little early, or running over', () {
      expect(pick([sync], '10:05', '10:50'), 'Weekly sync');
      expect(pick([sync], '09:52', '09:55'), 'Weekly sync');
      expect(pick([sync], '10:10', '11:30'), 'Weekly sync');
    });

    test('ignores other times, whole days, blocks and cancelled events', () {
      expect(pick([sync], '11:00', '11:20'), isNull);
      expect(pick([sync], '10:50', '12:00'), isNull);
      expect(pick([sync], '09:30', '09:40'), isNull);
      for (final event in [
        _event('Birthday', '00:00', '23:00', allDay: true),
        _event('Work', '09:00', '18:00'),
        _event('Lunch', '10:00', '11:00', status: EventStatus.Canceled),
        _event('  ', '10:00', '11:00'),
      ]) {
        expect(pick([event], '10:05', '10:30'), isNull);
      }
    });

    test('takes the event that starts closest when two fit', () {
      final long = _event('Workshop', '08:00', '12:00');
      expect(pick([long, sync], '10:02', '10:40'), 'Weekly sync');
      final next = _event('Client call', '11:00', '12:00');
      expect(pick([sync, next], '10:58', '11:40'), 'Client call');
    });
  });

  test('cleans up the name from the AI', () {
    expect(NameService.parse('{"name": "\\"Flat viewing.\\""}'), 'Flat viewing');
    expect(NameService.parse('{"name": "Lunch with Speaker 2"}'), 'Lunch');
    expect(NameService.parse('{"name": null}'), isNull);
    expect(NameService.parse('{"name": " "}'), isNull);
    final long = NameService.parse('{"name": "${'word ' * 20}"}')!;
    expect(long.length, lessThanOrEqualTo(50));
    expect(long, endsWith('word'));
    expect(() => NameService.parse('oops'), throwsA(isA<AiException>()));
  });

  group('naming', () {
    late _Namer namer;
    late _Calendar calendar;
    late _Store store;
    late bool named;
    late bool hasKey;

    setUp(() {
      namer = _Namer();
      calendar = _Calendar();
      store = _Store();
      named = false;
      hasKey = true;
    });

    RecordingNames create() => RecordingNames(
      config: () => AiConfig(claudeApiKey: hasKey ? 'k' : null),
      source: (_) async => named
          ? null
          : (
              start: DateTime(2026, 12, 28, 10),
              length: () async => const Duration(minutes: 5),
              segments: const [
                TranscriptSegment(
                  id: 0,
                  startMs: 0,
                  endMs: 1,
                  speaker: '',
                  text: 'hello',
                ),
              ],
              speakerNames: const <String, String>{},
            ),
      calendar: calendar,
      service: namer,
      store: store,
    );

    test('the calendar comes first and needs no AI', () async {
      calendar.event = 'Weekly sync';
      hasKey = false;
      final names = create();
      await names.name('file:1');
      expect(names['file:1'], 'Weekly sync');
      expect(namer.calls, 0);
    });

    test('without an event the topic is used, and kept after a restart', () async {
      final names = create();
      await names.name('file:1');
      expect(names['file:1'], 'Contract with Rachel');
      final again = create();
      await again.load();
      expect(again['file:1'], 'Contract with Rachel');
    });

    test('no clear subject is remembered, a failure is not', () async {
      final names = create();
      namer.result = null;
      await names.name('file:1');
      expect(names['file:1'], isNull);
      expect(names.wasTried('file:1'), isTrue);
      namer.error = const AiException('Offline');
      await names.name('file:2');
      expect(names.wasTried('file:2'), isFalse);
      expect(names.error, 'Offline');
      expect(names.left, 0);
    });

    test('skips recordings the user named or deleted meanwhile', () async {
      final names = create();
      named = true;
      await names.name('file:1');
      expect(namer.calls, 0);
      named = false;
      namer.gate = Completer();
      final run = names.name('file:2');
      await pumpEventQueue();
      await names.recordingDeleted('file:2');
      namer.gate!.complete();
      await run;
      expect(names.wasTried('file:2'), isFalse);
    });
  });

  test('a typed name wins, then the found name, then the date', () async {
    final namer = _Namer();
    final c = RecorderController(
      loadPersistedState: false,
      nameService: namer,
      calendarService: _Calendar(),
    )..setAiConfig(const AiConfig(claudeApiKey: 'k'));
    addTearDown(c.dispose);
    c
      ..exportedPaths = ['/tmp/100.wav', '/tmp/200_My name.wav']
      ..rememberTranscript('/tmp/100.wav', 'Some transcript')
      ..rememberTranscript('/tmp/200_My name.wav', 'Some transcript');
    String title(String path) =>
        c.recordingView(RecordingReference(path: path)).title;
    expect(title('/tmp/100.wav'), c.recordingDateTitle(100));
    expect(c.unnamedRecordings, {'file:100'});
    c.nameOlderRecordings();
    await c.recordingNames.name('file:200');
    await pumpEventQueue();
    expect(title('/tmp/100.wav'), 'Contract with Rachel');
    expect(title('/tmp/200_My name.wav'), 'My name');
    expect(c.unnamedRecordings, isEmpty);
    expect(namer.calls, 1);
  });
}
