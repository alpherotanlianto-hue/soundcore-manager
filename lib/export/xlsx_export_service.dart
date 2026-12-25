import 'dart:io';

import 'package:excel/excel.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/summary_service.dart';
import '../ai/transcript_segment.dart';

/// Builds a two-sheet XLSX: "Original Transcript" (speaker | speech) and
/// "Summary" (Key takeaways / Content / Data visualization).
class XlsxExportService {
  /// Builds the XLSX in a background isolate so a large export doesn't freeze
  /// the UI. `summary` and `segments` are serialized to isolate-safe maps.
  static Future<List<int>> buildInIsolate({
    required String transcript,
    required RecordingSummary summary,
    List<TranscriptSegment> segments = const [],
    Map<String, String> speakerNames = const {},
    DateTime? recordedAt,
  }) {
    return compute(
      _buildXlsxInIsolate,
      <String, dynamic>{
        'transcript': transcript,
        'summary': summary.toJson(),
        'segments': [for (final s in segments) s.toJson()],
        'speakerNames': speakerNames,
        'recordedAtMs': recordedAt?.millisecondsSinceEpoch,
      },
    );
  }

  static List<int> build({
    required String transcript,
    required RecordingSummary summary,
    List<TranscriptSegment> segments = const [],
    Map<String, String> speakerNames = const {},
    DateTime? recordedAt,
  }) {
    final excel = Excel.createExcel();
    excel.rename('Sheet1', 'Summary');
    excel.copy('Summary', 'Original Transcript');

    final summarySheet = excel['Summary'];
    final transcriptSheet = excel['Original Transcript'];
    _fillTranscript(
      transcriptSheet,
      transcript,
      segments: segments,
      speakerNames: speakerNames,
      recordedAt: recordedAt,
    );
    _fillSummary(summarySheet, summary);
    final bytes = excel.save();
    if (bytes == null) {
      throw StateError('Excel export produced no data');
    }
    return bytes;
  }

  static Future<File> saveToFile(
    List<int> bytes, {
    required String fileName,
  }) async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File(p.join(dir.path, fileName));
    await file.writeAsBytes(bytes, flush: true);
    return file;
  }

  static String _formatRecordedAt(DateTime dt) {
    String pad(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}/${pad(dt.month)}/${pad(dt.day)} '
        '${pad(dt.hour)}:${pad(dt.minute)}';
  }

  static void _fillTranscript(
    Sheet sheet,
    String transcript, {
    List<TranscriptSegment> segments = const [],
    Map<String, String> speakerNames = const {},
    DateTime? recordedAt,
  }) {
    sheet.setColumnWidth(0, 12); // Timestamp ("[01:23:45]" = 10 chars)
    sheet.setColumnWidth(1, 16); // Speaker
    sheet.setColumnWidth(2, 80); // Text (wrapped)
    var row = 0;
    if (recordedAt != null) {
      _write(sheet, 0, row, 'Recorded on: ${_formatRecordedAt(recordedAt)}');
      row += 2;
    }
    _writeBold(sheet, 0, row, 'Timestamp');
    _writeBold(sheet, 1, row, 'Speaker');
    _writeBold(sheet, 2, row, 'Text');
    row++;
    if (segments.isNotEmpty) {
      for (final segment in segments) {
        _write(sheet, 0, row, formatTimestampMs(segment.startMs));
        _write(
          sheet,
          1,
          row,
          speakerLabel(segment.speaker, speakerNames),
        );
        _writeWrap(sheet, 2, row, segment.text);
        row++;
      }
      return;
    }
    // Legacy plain-text transcript: leave the Timestamp cell blank.
    for (final line in transcript.split(RegExp(r'\n+'))) {
      final text = line.trim();
      if (text.isEmpty) continue;
      final m = RegExp(r'^Speaker\s+([^\s:]+):\s*(.*)$').firstMatch(text);
      if (m != null && (m.group(2) ?? '').trim().isNotEmpty) {
        _write(sheet, 0, row, '');
        _write(sheet, 1, row, 'Speaker ${m.group(1)}');
        _writeWrap(sheet, 2, row, m.group(2)!.trim());
      } else {
        _write(sheet, 0, row, '');
        _write(sheet, 1, row, '');
        _writeWrap(sheet, 2, row, text);
      }
      row++;
    }
  }

  static void _fillSummary(Sheet sheet, RecordingSummary summary) {
    sheet.setColumnWidth(0, 100);
    sheet.setColumnWidth(1, 100);
    var row = 0;

    _writeBold(sheet, 0, row, 'Key takeaways');
    row++;
    for (final kp in summary.keyPoints) {
      _writeWrap(sheet, 0, row, '• $kp');
      row++;
    }
    row++;

    _writeBold(sheet, 0, row, 'Content');
    row++;
    final sections = summary.contentSections.isNotEmpty
        ? summary.contentSections
        : (summary.summary.trim().isNotEmpty
              ? [
                  SummaryContentSection(title: 'Summary', content: summary.summary),
                ]
              : const <SummaryContentSection>[]);
    for (final section in sections) {
      _write(sheet, 0, row, section.title);
      row++;
      _writeWrap(sheet, 0, row, section.content);
      row++;
      row++; // blank between sections
    }

    _writeBold(sheet, 0, row, 'Data visualization');
    row++;
    for (final table in summary.tables) {
      _write(sheet, 0, row, table.title);
      row++;
      for (var c = 0; c < table.headers.length; c++) {
        _writeBold(sheet, c, row, table.headers[c]);
      }
      row++;
      for (final dataRow in table.rows) {
        for (var c = 0; c < dataRow.length; c++) {
          _write(sheet, c, row, dataRow[c]);
        }
        row++;
      }
      row++;
    }

    for (var i = 0; i < summary.charts.length; i++) {
      final chart = summary.charts[i];
      _write(sheet, 0, row, 'Exhibit ${i + 1}: ${chart.title} (${chart.type})');
      row++;
      final table = chart.tableIndex >= 0 &&
              chart.tableIndex < summary.tables.length
          ? summary.tables[chart.tableIndex]
          : null;
      if (table != null) {
        row = _renderChart(sheet, row, chart, table);
      }
      row++;
    }
  }

  static double? _num(String s) =>
      double.tryParse(s.replaceAll(RegExp(r'[^0-9.\-]'), ''));

  static int _renderChart(
    Sheet sheet,
    int row,
    SummaryChart chart,
    SummaryTable table,
  ) {
    switch (chart.type) {
      case 'line':
        return _renderLineChart(sheet, row, table);
      case 'pie':
        return _renderPieChart(sheet, row, table);
      case 'progress':
        return _renderProgressChart(sheet, row, table);
      case 'split_bar':
        return _renderSplitBarChart(sheet, row, table);
      case 'stacked_bar':
        return _renderStackedBarChart(sheet, row, table);
      case 'timeline':
        return _renderTimelineChart(sheet, row, table);
      case 'tree':
        return _renderTreeChart(sheet, row, table);
      case 'scatter':
      case 'plot':
        return _renderScatterChart(sheet, row, table);
      case 'bar':
      default:
        return _renderBarChart(sheet, row, table);
    }
  }

  static int _renderBarChart(Sheet sheet, int row, SummaryTable table) {
    if (table.headers.isEmpty || table.rows.isEmpty) return row;
    final valueCol = table.headers.length - 1;
    var max = 0.0;
    for (final r in table.rows) {
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v != null && v > max) max = v;
    }
    if (max <= 0) return row;
    for (final r in table.rows) {
      final label = r.isNotEmpty ? r[0] : '';
      final raw = r.length > valueCol ? r[valueCol] : '';
      final v = _num(raw);
      final bars = v == null ? 0 : ((v / max) * 30).round();
      _write(sheet, 0, row, label);
      _write(sheet, 1, row, '${'█' * bars} $raw');
      row++;
    }
    return row;
  }

  static int _renderLineChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    final values = <double>[];
    final labels = <String>[];
    for (final r in table.rows) {
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v != null) {
        values.add(v);
        labels.add(r.isNotEmpty ? r[0] : '');
      }
    }
    if (values.isEmpty) return row;
    var max = values.first;
    var min = values.first;
    for (final v in values) {
      if (v > max) max = v;
      if (v < min) min = v;
    }
    const chars = '▁▂▃▄▅▆▇█';
    final range = max - min;
    var spark = '';
    for (final v in values) {
      final t = range == 0 ? 0.5 : (v - min) / range;
      final idx = (t * (chars.length - 1)).round().clamp(0, chars.length - 1);
      spark += chars[idx];
    }
    _write(sheet, 0, row, spark);
    row++;
    _write(sheet, 0, row, labels.join('  '));
    row++;
    return row;
  }

  static int _renderPieChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    final entries = <(String, double)>[];
    var total = 0.0;
    for (final r in table.rows) {
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v != null) {
        entries.add((r.isNotEmpty ? r[0] : '', v));
        total += v;
      }
    }
    if (total <= 0) return row;
    for (final (label, v) in entries) {
      final pct = v / total * 100;
      final bars = (pct / 100 * 40).round();
      _write(sheet, 0, row, '$label — ${pct.toStringAsFixed(1)}%');
      _write(sheet, 1, row, '█' * bars);
      _write(sheet, 2, row, '$v');
      row++;
    }
    return row;
  }

  static int _renderProgressChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    for (final r in table.rows) {
      final label = r.isNotEmpty ? r[0] : '';
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v == null) continue;
      final pct = v.clamp(0.0, 100.0);
      final filled = (pct / 100 * 30).round();
      _write(sheet, 0, row, '$label ${pct.toStringAsFixed(0)}%');
      _write(sheet, 1, row, '${'█' * filled}${'░' * (30 - filled)}');
      row++;
    }
    return row;
  }

  static int _renderSplitBarChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    final entries = <(String, double)>[];
    var total = 0.0;
    for (final r in table.rows) {
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v != null) {
        entries.add((r.isNotEmpty ? r[0] : '', v));
        total += v;
      }
    }
    if (total <= 0) return row;
    const shades = ['█', '▓', '▒', '░'];
    var bar = '';
    final legend = <String>[];
    for (var i = 0; i < entries.length; i++) {
      final (label, v) = entries[i];
      final seg = (v / total * 40).round();
      bar += shades[i % shades.length] * seg;
      legend.add('$label=${(v / total * 100).toStringAsFixed(0)}%');
    }
    _write(sheet, 0, row, bar);
    row++;
    _write(sheet, 0, row, legend.join('  '));
    row++;
    return row;
  }

  static int _renderScatterChart(Sheet sheet, int row, SummaryTable table) {
    if (table.headers.length < 2) return row;
    final points = <(double, double)>[];
    var maxX = 0.0;
    var maxY = 0.0;
    for (final r in table.rows) {
      final x = _num(r.isNotEmpty ? r[0] : '');
      final y = _num(r.length > 1 ? r[1] : '');
      if (x != null && y != null) {
        points.add((x, y));
        if (x > maxX) maxX = x;
        if (y > maxY) maxY = y;
      }
    }
    if (points.isEmpty || maxX <= 0 || maxY <= 0) return row;
    const gridH = 8;
    const gridW = 24;
    for (var gy = gridH; gy >= 0; gy--) {
      var line = '';
      for (var gx = 0; gx <= gridW; gx++) {
        final px = gx / gridW * maxX;
        final py = gy / gridH * maxY;
        var ch = ' ';
        for (final (x, y) in points) {
          final dx = (x - px).abs() / (maxX + 0.0001);
          final dy = (y - py).abs() / (maxY + 0.0001);
          if (dx < 0.03 && dy < 0.12) {
            ch = '•';
            break;
          }
        }
        line += ch;
      }
      _write(sheet, 0, row, line);
      row++;
    }
    return row;
  }

  static int _renderStackedBarChart(Sheet sheet, int row, SummaryTable table) {
    if (table.headers.length < 2 || table.rows.isEmpty) return row;
    final seriesNames = table.headers.sublist(1);
    var maxTotal = 0.0;
    final rowTotals = <double>[];
    for (final r in table.rows) {
      var total = 0.0;
      for (var c = 1; c < r.length && c < table.headers.length; c++) {
        total += _num(r[c]) ?? 0.0;
      }
      rowTotals.add(total);
      if (total > maxTotal) maxTotal = total;
    }
    if (maxTotal <= 0) return row;
    const shades = ['█', '▓', '▒', '░'];
    final legend = <String>[];
    for (var i = 0; i < seriesNames.length; i++) {
      legend.add('${shades[i % shades.length]} ${seriesNames[i]}');
    }
    _write(sheet, 0, row, legend.join('   '));
    row++;
    for (var i = 0; i < table.rows.length; i++) {
      final r = table.rows[i];
      final label = r.isNotEmpty ? r[0] : '';
      var bar = '';
      for (var c = 1; c < r.length && c < table.headers.length; c++) {
        final v = _num(r[c]) ?? 0.0;
        final seg = (v / maxTotal * 40).round();
        bar += shades[(c - 1) % shades.length] * seg;
      }
      _write(sheet, 0, row, label);
      _write(sheet, 1, row, bar);
      row++;
    }
    return row;
  }

  static int _renderTimelineChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    final entries = <(String, double)>[];
    for (final r in table.rows) {
      final v = _num(r.length > valueCol ? r[valueCol] : '');
      if (v != null) entries.add((r.isNotEmpty ? r[0] : '', v));
    }
    if (entries.isEmpty) return row;
    _write(sheet, 0, row, entries.map((e) => '${e.$2}').join('    '));
    row++;
    var line = '';
    for (var i = 0; i < entries.length; i++) {
      line += '•';
      if (i < entries.length - 1) line += '───';
    }
    _write(sheet, 0, row, line);
    row++;
    _write(sheet, 0, row, entries.map((e) => e.$1).join('    '));
    row++;
    return row;
  }

  static int _renderTreeChart(Sheet sheet, int row, SummaryTable table) {
    final valueCol = table.headers.length - 1;
    for (final r in table.rows) {
      final path = r.isNotEmpty ? r[0] : '';
      final value = r.length > valueCol ? r[valueCol] : '';
      final parts = path
          .split(RegExp(r'\s*[>/]\s*'))
          .where((p) => p.isNotEmpty)
          .toList();
      final depth = parts.isEmpty ? 0 : parts.length - 1;
      final name = parts.isEmpty ? path : parts.last;
      final indent = '   ' * depth;
      final connector = depth == 0 ? '' : '└─ ';
      final valSuffix = value.isEmpty ? '' : ': $value';
      _write(sheet, 0, row, '$indent$connector$name$valSuffix');
      row++;
    }
    return row;
  }


  static void _write(Sheet sheet, int col, int row, String text) {
    sheet
        .cell(CellIndex.indexByColumnRow(columnIndex: col, rowIndex: row))
        .value = TextCellValue(text);
  }

  static void _writeBold(Sheet sheet, int col, int row, String text) {
    final cell = sheet.cell(
      CellIndex.indexByColumnRow(columnIndex: col, rowIndex: row),
    );
    cell.value = TextCellValue(text);
    cell.cellStyle = CellStyle(bold: true);
  }

  static void _writeWrap(Sheet sheet, int col, int row, String text) {
    final cell = sheet.cell(
      CellIndex.indexByColumnRow(columnIndex: col, rowIndex: row),
    );
    cell.value = TextCellValue(text);
    cell.cellStyle = CellStyle(textWrapping: TextWrapping.WrapText);
  }
}

/// Isolate entry point for [XlsxExportService.buildInIsolate].
List<int> _buildXlsxInIsolate(Map<String, dynamic> args) {
  final summaryJson = args['summary'];
  final summary = summaryJson is Map
      ? RecordingSummary.fromJson(Map<String, dynamic>.from(summaryJson))
      : RecordingSummary(
          summary: '',
          keyPoints: const [],
          decisions: const [],
          actions: const [],
          uncertainties: const [],
          rejectedActions: const [],
          template: SummaryTemplate.general,
        );
  final recordedAtMs = args['recordedAtMs'] as int?;
  return XlsxExportService.build(
    transcript: args['transcript'] as String,
    summary: summary,
    segments: decodeTranscriptSegments(args['segments']),
    speakerNames: Map<String, String>.from(args['speakerNames'] as Map),
    recordedAt: recordedAtMs == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(recordedAtMs),
  );
}
