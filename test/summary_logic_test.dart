import 'package:anker_recorder/ai/summary_service.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _value({
  List<Map<String, dynamic>> actions = const [],
}) {
  return {
    'summary': 's',
    'keyPoints': ['k'],
    'decisions': const [],
    'uncertainties': [],
    'actions': actions,
  };
}

void main() {
  group('reviewActions', () {
    test('accepts an action with a real [id] and rejects fake evidence', () {
      const segments = [
        SummarySegment(id: 0, speaker: 'Speaker 1', text: 'we shipped v2'),
        SummarySegment(id: 1, speaker: 'Speaker 2', text: 'the deal closed'),
      ];
      final source = [
        SummaryService.renderSegment(segments[0]),
        SummaryService.renderSegment(segments[1]),
      ].join('\n');
      final result = SummaryService.reviewActions(
        _value(actions: [
          {'task': 'ship v2', 'evidence': '[0]', 'owner': 'Alice', 'due_date': 'Monday'},
          {'task': 'fake', 'evidence': 'not in source'},
        ]),
        source,
        segments,
      );
      expect(result['actions'], hasLength(1));
      expect(result['actions'][0]['task'], 'ship v2');
      expect(result['rejected_actions'], hasLength(1));
      expect(result['rejected_actions'][0]['reason'], 'EVIDENCE_NOT_IN_SOURCE');
    });

    test('clears owner/due_date not present in the evidence', () {
      const segments = [
        SummarySegment(id: 0, speaker: 'Speaker 1', text: 'we shipped v2'),
      ];
      final source = SummaryService.renderSegment(segments[0]);
      final result = SummaryService.reviewActions(
        _value(actions: [
          {'task': 'ship', 'evidence': '[0]', 'owner': 'Bob', 'due_date': 'Tuesday'},
        ]),
        source,
        segments,
      );
      expect(result['actions'][0]['owner'], isNull);
      expect(result['actions'][0]['due_date'], isNull);
    });
  });

  group('dedup', () {
    test('offsets table_index across chunks and removes duplicates', () {
      final parts = [
        {
          'summary': 's',
          'keyPoints': ['a'],
          'decisions': [],
          'uncertainties': [],
          'actions': [],
          'rejected_actions': [],
          'contentSections': [],
          'tables': [
            {'title': 't1', 'headers': [], 'rows': []},
          ],
          'charts': [
            {'type': 'bar', 'title': 'c1', 'table_index': 0},
          ],
        },
        {
          'summary': 's',
          'keyPoints': ['a', 'b'],
          'decisions': [],
          'uncertainties': [],
          'actions': [],
          'rejected_actions': [],
          'contentSections': [],
          'tables': [
            {'title': 't2', 'headers': [], 'rows': []},
          ],
          'charts': [
            {'type': 'line', 'title': 'c2', 'table_index': 0},
          ],
        },
      ];
      final result = SummaryService.dedup(parts, 'merged');
      expect(result['keyPoints'], ['a', 'b']);
      expect(result['tables'], hasLength(2));
      expect(result['charts'][0]['table_index'], 0);
      expect(result['charts'][1]['table_index'], 1);
    });
  });

  group('chunkBySegments', () {
    test('never splits a segment across chunks', () {
      final segments = [
        for (var i = 0; i < 6; i++)
          SummarySegment(id: i, speaker: 'Speaker $i', text: 'word$i-' * 20),
      ];
      final chunks = SummaryService.chunkBySegments(segments, 150);
      expect(chunks.length, greaterThan(1));
      for (final s in segments) {
        final occurrences = chunks.where((c) => c.contains(s.text)).length;
        expect(occurrences, 1, reason: 'segment ${s.id} split across chunks');
      }
    });
  });
}
