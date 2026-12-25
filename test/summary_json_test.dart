import 'package:anker_recorder/ai/summary_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RecordingSummary JSON round-trips through toJson/fromJson', () {
    final summary = RecordingSummary(
      title: 'Quarterly review',
      summary: 'Penetration grew 5% year over year.',
      keyPoints: const ['k1', 'k2'],
      decisions: const ['d1'],
      actions: const [
        SummaryAction(task: 't', evidence: '[0]', owner: 'me', dueDate: '2026-01-01'),
      ],
      uncertainties: const ['u1'],
      rejectedActions: const [
        SummaryRejectedAction(task: 'r', evidence: '[1]', reason: 'no source'),
      ],
      template: SummaryTemplate.meeting,
      humanReviewRequired: true,
      contentSections: const [
        SummaryContentSection(title: 'c', content: 'body'),
      ],
      tables: const [
        SummaryTable(title: 'tbl', headers: ['a'], rows: [['1']]),
      ],
      charts: const [
        SummaryChart(type: 'bar', title: 'chart', tableIndex: 0),
      ],
    );

    final decoded = RecordingSummary.fromJson(summary.toJson());
    expect(decoded.title, 'Quarterly review');
    expect(decoded.summary, 'Penetration grew 5% year over year.');
    expect(decoded.keyPoints, const ['k1', 'k2']);
    expect(decoded.decisions, const ['d1']);
    expect(decoded.actions.single.task, 't');
    expect(decoded.actions.single.evidence, '[0]');
    expect(decoded.actions.single.owner, 'me');
    expect(decoded.actions.single.dueDate, '2026-01-01');
    expect(decoded.uncertainties, const ['u1']);
    expect(decoded.rejectedActions.single.reason, 'no source');
    expect(decoded.template, SummaryTemplate.meeting);
    expect(decoded.contentSections.single.title, 'c');
    expect(decoded.tables.single.headers, const ['a']);
    expect(decoded.charts.single.type, 'bar');
  });

  test('SummaryChart.fromJson parses table_index and type', () {
    final chart = SummaryChart.fromJson(const {
      'type': 'pie',
      'title': 'Share',
      'table_index': 2,
    });
    expect(chart.type, 'pie');
    expect(chart.title, 'Share');
    expect(chart.tableIndex, 2);
  });
}
