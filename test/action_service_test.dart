import 'dart:convert';

import 'package:anker_recorder/ai/action_service.dart';
import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/summary_service.dart';
import 'package:anker_recorder/export/ai_handoff.dart';
import 'package:anker_recorder/export/calendar_service.dart';
import 'package:anker_recorder/state/action_inbox.dart';
import 'package:device_calendar/device_calendar.dart';
import 'package:flutter_test/flutter_test.dart';

const _segments = [
  SummarySegment(id: 0, speaker: 'Ana', text: 'Let’s meet Friday at 3.'),
  SummarySegment(id: 1, speaker: 'Budi', text: 'I will send the invoice soon'),
];

Map<String, Object?> _action([Map<String, Object?> changes = const {}]) => {
  'title': 'Meet Ana',
  'owner': null,
  'when_said': 'Friday at 3',
  'date': '2027-01-01',
  'time': '15:00',
  'duration_minutes': null,
  'evidence': "let's meet friday at 3",
  ...changes,
};

List<FoundAction> _parse(List<Object?> actions) => ActionService.parse(
  jsonEncode({'actions': actions}),
  _segments,
  recordedAt: DateTime(2026, 12, 26, 10),
);

void main() {
  test('the prompt lists real weekdays from the recording date on', () {
    final prompt = ActionService.systemPrompt(DateTime(2026, 12, 26, 9, 5));
    expect(prompt, contains('made on Saturday 2026-12-26 at 09:05'));
    expect(prompt, contains('2027-01-01 Friday'));
    expect(prompt, isNot(contains('2027-01-16')));
    expect(prompt, isNot(contains('after midnight')));
    expect(
      ActionService.systemPrompt(DateTime(2026, 12, 27, 0, 40)),
      contains('明天) is 2026-12-27'),
    );
    expect(
      ActionService.systemPrompt(null),
      contains('recording date is unknown'),
    );
  });

  test('reads dates and times that DeepSeek left without quotes', () {
    final reply = jsonEncode({
      'actions': [_action()],
    }).replaceAll('"2027-01-01"', '2027-01-01').replaceAll('"15:00"', '15:00');
    expect(() => jsonDecode(reply), throwsFormatException);
    final action = ActionService.parse(
      reply,
      _segments,
      recordedAt: DateTime(2026, 12, 26),
    ).single;
    expect(action.due, DateTime(2027, 1, 1, 15));
  });

  test('accepts a day and a time that were said apart', () {
    final action = _parse([
      _action({'when_said': 'Friday ... soon'}),
    ]).single;
    expect(action.due, DateTime(2027, 1, 1, 15));
    expect(
      _parse([
        _action({'when_said': 'Friday ... noon'}),
      ]).single.due,
      isNull,
    );
  });

  test('takes speaker labels out of titles', () {
    const titles = {
      'Lunch with Speaker 2 at Din Tai Fung': 'Lunch at Din Tai Fung',
      'Send the file to Speaker 1': 'Send the file',
      'Revisi kontrak dan kirim ke Speaker 1 lewat email':
          'Revisi kontrak dan kirim lewat email',
      '把报价单发给Speaker 1': '把报价单发给对方',
      "Drop off the drill at Speaker 1's place":
          "Drop off the drill at the other person's place",
      'Meet with Speaker 2 and Kevin': 'Meet with the other person and Kevin',
      'Call Rachel': 'Call Rachel',
    };
    titles.forEach(
      (title, expected) =>
          expect(ActionService.withoutSpeakerLabels(title), expected),
    );
  });

  test('keeps a spoken date and time despite tidied punctuation', () {
    final action = _parse([_action()]).single;
    expect(action.due, DateTime(2027, 1, 1, 15));
    expect(action.hasTime, isTrue);
  });

  test('drops actions whose quote was never said', () {
    expect(_parse([_action({'evidence': 'buy a boat'})]), isEmpty);
    expect(_parse([_action({'evidence': '...'})]), isEmpty);
  });

  test('accepts a segment number as the quote', () {
    final action = _parse([_action({'evidence': '[1]'})]).single;
    expect(action.evidence, 'I will send the invoice soon');
  });

  test('clears dates that are invented, impossible or before the recording', () {
    for (final changes in [
      {'when_said': 'on Monday'},
      {'when_said': null},
      {'date': '2027-02-30'},
      {'date': '2026-12-25'},
      {'date': 'Friday'},
    ]) {
      final action = _parse([_action(changes)]).single;
      expect(action.due, isNull, reason: '$changes');
      expect(action.hasTime, isFalse);
    }
  });

  test('an impossible time leaves an all-day date', () {
    final action = _parse([_action({'time': '25:00'})]).single;
    expect(action.due, DateTime(2027, 1, 1));
    expect(action.hasTime, isFalse);
  });

  test('works with Chinese and with accents', () {
    final found = ActionService.parse(
      jsonEncode({
        'actions': [
          _action({'evidence': '周五下午三点开会', 'when_said': '周五下午三点'}),
          _action({'title': 'x', 'evidence': '你好吗'}),
        ],
      }),
      const [SummarySegment(id: 0, text: '好，周五下午三点开会。')],
    );
    expect(found, hasLength(1));
    expect(found.single.due, DateTime(2027, 1, 1, 15));
  });

  test('rejects a reply that is not a list of actions', () {
    for (final reply in ['nope', '[]', '{"actions": 1}']) {
      expect(
        () => ActionService.parse(reply, _segments),
        throwsA(isA<AiException>()),
      );
    }
  });

  group('calendar event', () {
    // Creating the plugin loads the time zone database.
    setUpAll(DeviceCalendarPlugin.new);
    ActionItem item({required bool hasTime}) => ActionItem(
      id: '1',
      recordingKey: 'file:1',
      title: 'Meet Ana',
      evidence: 'q',
      due: hasTime ? DateTime(2027, 1, 1, 15) : DateTime(2027, 1, 31),
      hasTime: hasTime,
    );

    test('a timed event keeps its moment in the phone time zone', () {
      final event = CalendarService.buildEvent(
        item(hasTime: true),
        'cal',
        getLocation('Asia/Singapore'),
      );
      expect(
        event.start!.millisecondsSinceEpoch,
        DateTime(2027, 1, 1, 15).millisecondsSinceEpoch,
      );
      expect(event.start!.location.name, 'Asia/Singapore');
      expect(event.end!.difference(event.start!), const Duration(hours: 1));
      expect(event.allDay, isFalse);
      expect(event.reminders!.single.minutes, 30);
    });

    test('an all-day event starts and ends on its own day', () {
      final event = CalendarService.buildEvent(
        item(hasTime: false),
        'cal',
        getLocation('America/New_York'),
      );
      expect(event.allDay, isTrue);
      expect(event.start!.toUtc(), DateTime.utc(2027, 1, 31));
      expect(event.end!.toUtc(), DateTime.utc(2027, 1, 31));
    });
  });

  test('an account’s own calendar comes before shared ones', () {
    final sorted = CalendarService.sortCalendars([
      Calendar(id: '1', name: 'Class', accountName: 'me@x.com'),
      Calendar(id: '2', name: 'me@x.com', accountName: 'me@x.com'),
    ]);
    expect(sorted.map((c) => c.id), ['2', '1']);
  });

  test('the handoff has the request, notes, to-dos and transcript', () {
    final text = buildHandoffText(
      request: HandoffRequest.followUp,
      title: 'Client call',
      recordedAt: DateTime(2026, 12, 26),
      actions: [
        ActionItem(
          id: '1',
          recordingKey: 'k',
          title: 'Send invoice',
          evidence: 'q',
          owner: 'Budi',
          due: DateTime(2027, 1, 1, 15),
          hasTime: true,
          status: ActionStatus.done,
        ),
      ],
      transcript: 'Ana: hi',
    );
    expect(text, startsWith('Draft a short follow-up message'));
    expect(text, contains('Recording: Client call\nRecorded: Sat 26 Dec 2026'));
    expect(
      text,
      contains('- Send invoice (Budi), due Fri 1 Jan 2027, 3:00 PM [done]'),
    );
    expect(text, endsWith('TRANSCRIPT\nAna: hi'));
    expect(
      buildHandoffText(request: HandoffRequest.notes, title: 'T'),
      'Recording: T',
    );
  });
}
