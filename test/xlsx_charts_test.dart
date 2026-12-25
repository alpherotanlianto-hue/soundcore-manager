import 'dart:io';

import 'package:anker_recorder/ai/summary_service.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/export/xlsx_export_service.dart';
import 'package:excel/excel.dart';
import 'package:flutter_test/flutter_test.dart';

final StringBuffer _report = StringBuffer();

SummaryTable _t(String title, List<String> headers, List<List<String>> rows) =>
    SummaryTable(title: title, headers: headers, rows: rows);

RecordingSummary _summary(List<SummaryTable> tables, List<SummaryChart> charts) =>
    RecordingSummary(
      summary: 'pilot',
      keyPoints: const ['pilot'],
      decisions: const [],
      actions: const [],
      uncertainties: const [],
      rejectedActions: const [],
      template: SummaryTemplate.general,
      tables: tables,
      charts: charts,
    );

/// Dumps every non-empty cell in the Summary sheet as "rN: col | col | ...".
String _dumpNonEmpty(Sheet sheet) {
  final buf = StringBuffer();
  final rows = sheet.rows;
  for (var r = 0; r < rows.length; r++) {
    final parts = <String>[];
    for (final cell in rows[r]) {
      final v = cell?.value?.toString() ?? '';
      if (v.isNotEmpty) parts.add(v);
    }
    if (parts.isNotEmpty) buf.writeln('r$r: ${parts.join(' | ')}');
  }
  return buf.toString();
}

void main() {
  tearDownAll(() {
    File('D:/xlsx_chart_report.txt').writeAsStringSync(_report.toString());
  });

  final cases = <({String type, SummaryTable table, String marker})>[
    (
      type: 'bar',
      table: _t('Count', ['Category', 'Count'], [
        ['A', '10'],
        ['B', '25'],
        ['C', '15'],
      ]),
      marker: '█',
    ),
    (
      type: 'line',
      table: _t('Revenue', ['Month', 'Revenue'], [
        ['Jan', '5'],
        ['Feb', '8'],
        ['Mar', '6'],
        ['Apr', '12'],
      ]),
      marker: '▁',
    ),
    (
      type: 'pie',
      table: _t('Share', ['Segment', 'Share'], [
        ['A', '30'],
        ['B', '50'],
        ['C', '20'],
      ]),
      marker: '—',
    ),
    (
      type: 'progress',
      table: _t('Progress', ['Goal', 'Progress'], [
        ['Onboarding', '70'],
        ['Training', '45'],
      ]),
      marker: '░',
    ),
    (
      type: 'split_bar',
      table: _t('Channel mix', ['Channel', 'Share'], [
        ['Online', '60'],
        ['Retail', '25'],
        ['Other', '15'],
      ]),
      marker: '▓',
    ),
    (
      type: 'scatter',
      table: _t('Correlation', ['X', 'Y'], [
        ['1', '2'],
        ['2', '4'],
        ['3', '3'],
        ['4', '5'],
        ['5', '7'],
      ]),
      marker: '•',
    ),
    (
      type: 'stacked_bar',
      table: _t('Sales by quarter', ['Quarter', 'ProductA', 'ProductB'], [
        ['Q1', '10', '20'],
        ['Q2', '15', '15'],
        ['Q3', '5', '25'],
      ]),
      marker: '▓',
    ),
    (
      type: 'timeline',
      table: _t('Weekly volume', ['Period', 'Value'], [
        ['Week1', '5'],
        ['Week2', '9'],
        ['Week3', '7'],
        ['Week4', '11'],
      ]),
      marker: '───',
    ),
    (
      type: 'tree',
      table: _t('Classification', ['Path', 'Outcome'], [
        ['Root', ''],
        ['Root > Yes', 'class A'],
        ['Root > No', 'class B'],
        ['Root > No > Small', 'class B1'],
      ]),
      marker: '└─',
    ),
  ];

  for (final c in cases) {
    test('${c.type} renders in xlsx', () {
      final summary = _summary(
        [c.table],
        [SummaryChart(type: c.type, title: c.table.title, tableIndex: 0)],
      );

      final bytes = XlsxExportService.build(
        transcript: 'Speaker A: hello world',
        summary: summary,
      );
      expect(bytes, isNotEmpty, reason: '${c.type} produced no xlsx bytes');

      final excel = Excel.decodeBytes(bytes);
      final sheet = excel['Summary'];
      final dump = _dumpNonEmpty(sheet);

      // Print the whole sheet so we can visually inspect each chart type.
      // ignore: avoid_print
      print('\n===== ${c.type} =====\n$dump');
      _report
        ..writeln('===== ${c.type} =====')
        ..write(dump)
        ..writeln();

      expect(
        dump,
        contains('Exhibit 1'),
        reason: '${c.type} missing exhibit header',
      );
      expect(
        dump,
        contains(c.marker),
        reason: '${c.type} missing its visual marker "${c.marker}"',
      );
    });
  }

  test('transcript sheet uses the names assigned to speakers', () {
    final bytes = XlsxExportService.build(
      transcript: '',
      summary: _summary(const [], const []),
      segments: const [
        TranscriptSegment(id: 0, startMs: 0, endMs: 1, speaker: '1', text: 'a'),
        TranscriptSegment(id: 1, startMs: 1, endMs: 2, speaker: '2', text: 'b'),
      ],
      speakerNames: const {'1': 'Ana'},
    );
    final dump = _dumpNonEmpty(
      Excel.decodeBytes(bytes)['Original Transcript'],
    );
    expect(dump, contains('Ana'));
    expect(dump, isNot(contains('Speaker 1')));
    expect(dump, contains('Speaker 2'));
  });
}
