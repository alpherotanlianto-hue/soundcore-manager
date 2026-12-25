import 'dart:io';

import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

/// A monologue of [count] words, one each 300 ms, with a full stop after
/// every tenth word.
TranscriptSegment _monologue(int count, {bool timed = true}) {
  final words = [
    for (var i = 0; i < count; i++) 'kata$i${i % 10 == 9 ? '.' : ''}',
  ];
  return TranscriptSegment(
    id: 7,
    startMs: 0,
    endMs: count * 300,
    speaker: '1',
    text: words.join(' '),
    words: [
      if (timed)
        for (var i = 0; i < count; i++)
          TranscriptWord(
            text: words[i],
            startMs: i * 300,
            endMs: i * 300 + 250,
          ),
    ],
  );
}

class _PlayingController extends RecorderController {
  _PlayingController() : super(loadPersistedState: false);

  void playAt(int ms) {
    isPlaying = true;
    duration = const Duration(minutes: 30);
    position = Duration(milliseconds: ms);
    notifyListeners();
  }
}

void main() {
  // The test font is far wider than the real one.
  setUpAll(() async {
    final font = FontLoader('Geist')
      ..addFont(
        File('assets/fonts/Geist-Bold.ttf').readAsBytes().then((b) => ByteData.sublistView(b)),
      );
    await font.load();
  });

  test('a monologue is split at sentences with exact times', () {
    final segment = _monologue(400);
    final parts = readingParts(segment);
    expect(parts.length, greaterThan(10));
    expect(parts.map((p) => p.text).join(' '), segment.text);
    for (final part in parts) {
      expect(part.id, 7);
      expect(part.text.length, lessThanOrEqualTo(240));
      expect(part.text, endsWith('.'));
      final first = int.parse(
        RegExp(r'\d+').firstMatch(part.text.split(' ').first)![0]!,
      );
      expect(part.startMs, first * 300);
      expect(segmentWords(part).first.startMs, first * 300);
    }
    expect(identical(readingParts(segment), parts), isTrue);
  });

  test('short segments and text without any timing stay whole', () {
    final short = _monologue(10);
    expect(readingParts(short), [short]);
    final untimed = TranscriptSegment(
      id: 0,
      startMs: 0,
      endMs: 0,
      speaker: '',
      text: 'kata ' * 200,
    );
    expect(readingParts(untimed), [untimed]);
  });

  test('a long sentence is split after a comma', () {
    final parts = readingParts(
      TranscriptSegment(
        id: 0,
        startMs: 0,
        endMs: 60000,
        speaker: '',
        text: List.filled(40, 'satu dua tiga empat,').join(' '),
      ),
    );
    expect(parts.length, greaterThan(3));
    expect(parts.every((p) => p.text.endsWith('empat,')), isTrue);
    expect(parts.every((p) => p.text.length <= 240), isTrue);
  });

  test('larger text and Chinese get shorter paragraphs', () {
    int longest(TranscriptSegment segment, double scale) => readingParts(
      segment,
      scale: scale,
    ).map((p) => p.text.length).reduce((a, b) => a > b ? a : b);

    final segment = _monologue(400);
    expect(longest(segment, 1.25), lessThanOrEqualTo(192));
    expect(longest(segment, 1.5), lessThanOrEqualTo(160));
    expect(
      readingParts(segment, scale: 1.5).map((p) => p.text).join(' '),
      segment.text,
    );
    final chinese = TranscriptSegment(
      id: 1,
      startMs: 0,
      endMs: 60000,
      speaker: '1',
      text: '今天我们谈谈工资。' * 60,
      words: [
        for (var i = 0; i < 540; i++)
          TranscriptWord(
            text: '今天我们谈谈工资。'[i % 9],
            startMs: i * 100,
            endMs: i * 100 + 90,
          ),
      ],
    );
    expect(longest(chinese, 1), lessThanOrEqualTo(120));
    expect(
      readingParts(chinese).every((p) => p.text.endsWith('。')),
      isTrue,
    );
  });

  test('a conversation with short turns is left as it is', () {
    final turns = [
      for (var i = 0; i < 20; i++)
        TranscriptSegment(
          id: i,
          startMs: i * 1000,
          endMs: i * 1000 + 900,
          speaker: '${i % 3}',
          text: 'Giliran bicara nomor $i.',
        ),
    ];
    for (final scale in [1.0, 1.25, 1.5]) {
      expect(turns.expand((t) => readingParts(t, scale: scale)), turns);
    }
  });

  test('text without punctuation or spaces is still split', () {
    for (final text in ['kata ' * 300, '等' * 900]) {
      final parts = readingParts(
        TranscriptSegment(
          id: 0,
          startMs: 0,
          endMs: 90000,
          speaker: '1',
          text: text.trim(),
          words: [
            if (!text.contains(' '))
              for (var i = 0; i < 900; i++)
                TranscriptWord(
                  text: '等',
                  startMs: i * 100,
                  endMs: i * 100 + 100,
                ),
          ],
        ),
      );
      expect(parts.length, greaterThan(3));
      expect(parts.every((p) => p.text.length <= 240), isTrue);
    }
  });

  for (final (timed, size) in [
    for (final timed in [true, false])
      for (final size in TranscriptFontSize.values) (timed, size),
  ]) {
    testWidgets('playback scrolls: timed $timed, ${size.name} text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final c = _PlayingController()..transcriptFontSize = size;
      addTearDown(c.dispose);
      final segment = _monologue(1000, timed: timed);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: MaterialApp(
            theme: AppTheme.light,
            home: Scaffold(
              body: RecordingTextReader(
                text: segment.text,
                live: false,
                segments: [segment],
              ),
            ),
          ),
        ),
      );
      for (final word in [0, 40, 80, 300, 700, 990]) {
        c.playAt(word * 300 + 100);
        await tester.pumpAndSettle();
        final text = find.textContaining(
          RegExp('kata$word\\b'),
          findRichText: true,
        );
        expect(text, findsWidgets, reason: 'word $word');
        final box = tester.getRect(text.first);
        expect(box.top, greaterThanOrEqualTo(0), reason: 'word $word');
        expect(box.bottom, lessThanOrEqualTo(844), reason: 'word $word');
      }

      // The whole paragraph being played fits on the screen.
      final playing = tester.getRect(
        find.textContaining(RegExp(r'kata990\b'), findRichText: true).first,
      );
      expect(playing.top, greaterThanOrEqualTo(0));
      expect(playing.bottom, lessThanOrEqualTo(844));

      // Only real word times may colour a word.
      final coloured = <String>[];
      for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
        rich.text.visitChildren((span) {
          if (span is TextSpan &&
              span.style?.color == AppColors.accent &&
              (span.text ?? '').startsWith('kata')) {
            coloured.add(span.text!.trim());
          }
          return true;
        });
      }
      expect(coloured, timed ? ['kata990'] : isEmpty);
    });
  }
}
