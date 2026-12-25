import 'package:anker_recorder/ai/transcript_cleaner.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('timestamp formatter: mm:ss under an hour', () {
    expect(formatTimestampMs((5 * 60 + 8) * 1000), '[05:08]');
    expect(formatTimestampMs(0), '[00:00]');
    expect(formatTimestampMs(59 * 60 * 1000 + 59 * 1000), '[59:59]');
  });

  test('timestamp formatter: hh:mm:ss at/over an hour', () {
    expect(
      formatTimestampMs((1 * 3600 + 23 * 60 + 45) * 1000),
      '[01:23:45]',
    );
    expect(formatTimestampMs(3600 * 1000), '[01:00:00]');
  });

  test('timestamp formatter: negative clamps to zero', () {
    expect(formatTimestampMs(-500), '[00:00]');
    expect(formatTimestampMs(-1), '[00:00]');
  });

  test('segments are built with timing from Soniox tokens', () {
    final tokens = [
      {'text': 'hello ', 'speaker': 1, 'start_ms': 0, 'end_ms': 500},
      {'text': 'world', 'speaker': 1, 'start_ms': 500, 'end_ms': 1200},
      {'text': '<end>'},
      {'text': 'thanks ', 'speaker': 2, 'start_ms': 2000, 'end_ms': 2600},
      {'text': 'again', 'speaker': 2, 'start_ms': 2600, 'end_ms': 3200},
    ];
    final segments = buildTranscriptSegments(tokens);
    expect(segments.length, 2);
    expect(segments[0].speaker, '1');
    expect(segments[0].startMs, 0);
    expect(segments[0].endMs, 1200);
    expect(segments[0].text, 'hello world');
    expect(segments[1].speaker, '2');
    expect(segments[1].startMs, 2000);
    expect(segments[1].text, 'thanks again');
    expect(renderSegmentsText(segments), '[00:00] Speaker 1: hello world\n[00:02] Speaker 2: thanks again');
  });

  test('segments ignore translation tokens and handle missing timing', () {
    final tokens = [
      {'text': 'hello ', 'speaker': 1},
      {'text': 'translated', 'translation_status': 'translation', 'speaker': 1},
      {'text': 'world', 'speaker': 1},
    ];
    final segments = buildTranscriptSegments(tokens);
    expect(segments.length, 1);
    expect(segments[0].text, 'hello world');
    expect(segments[0].startMs, 0);
    expect(segments[0].endMs, 0);
  });

  test('Stage A removes fillers and only filler-like repeats; keeps real repeats', () {
    final segments = [
      const TranscriptSegment(
        id: 0,
        startMs: 0,
        endMs: 1000,
        speaker: '1',
        text: 'um, yeah yeah I think very very clear',
      ),
      const TranscriptSegment(
        id: 1,
        startMs: 1000,
        endMs: 2000,
        speaker: '2',
        text: 'the teacher said millimeter and er results',
      ),
    ];
    expect(
      cleanSegmentsLocal([
        const TranscriptSegment(
          id: 0,
          startMs: 0,
          endMs: 1,
          speaker: '1',
          text: 'Um, hi, so, uh, quick one, um, uh, ok',
        ),
      ]).single.text,
      'hi, so, quick one, ok',
    );
    final cleaned = cleanSegmentsLocal(segments);
    expect(cleaned[0].text, 'yeah I think very very clear');
    // "very very" (real emphasis) is kept; "teacher"/"millimeter" not stripped.
    expect(cleaned[1].text, 'the teacher said millimeter and results');
    // ids/timestamps unchanged
    expect(cleaned[1].id, 1);
    expect(cleaned[1].startMs, 1000);
    expect(cleaned[1].endMs, 2000);
  });

  TranscriptSegment fromPieces(List<String> pieces, {String? text}) {
    final segment = buildTranscriptSegments([
      for (var i = 0; i < pieces.length; i++)
        {
          'text': pieces[i],
          'speaker': 1,
          'start_ms': i * 100,
          'end_ms': i * 100 + 60,
        },
    ]).single;
    return text == null ? segment : segment.copyWith(text: text);
  }

  List<(String, int)> timed(TranscriptSegment segment) {
    final words = segmentWords(segment);
    expect(words.map((w) => w.text).join(), segment.text);
    for (var i = 0; i + 1 < words.length; i++) {
      expect(words[i].endMs, words[i + 1].startMs);
      expect(words[i].endMs, greaterThanOrEqualTo(words[i].startMs));
    }
    return [for (final w in words) (w.text.trim(), w.startMs)];
  }

  test('playback words are whole words, not Soniox pieces', () {
    expect(
      timed(fromPieces(['The', ' rec', 'ord', 'ing', ' is', ' do', 'ne', '.'])),
      [('The', 0), ('recording', 100), ('is', 400), ('done.', 500)],
    );
  });

  test('playback words follow corrected text', () {
    final words = timed(
      fromPieces(
        ['Um', ',', ' meet', 'ing', ' with', ' Bu', 'ddy', ' to', 'day'],
        text: 'meeting with Pak Budi today',
      ),
    );
    expect(words.map((w) => w.$1), ['meeting', 'with', 'Pak', 'Budi', 'today']);
    // Unchanged words keep their own time; changed ones fall in between.
    expect(words[0].$2, 200);
    expect(words[1].$2, 400);
    expect(words[2].$2, inExclusiveRange(400, 700));
    expect(words[3].$2, inExclusiveRange(words[2].$2, 700));
    expect(words[4].$2, 700);
  });

  test('playback words in text without spaces keep the pieces', () {
    expect(timed(fromPieces(['我们', '明天', '去', '。', ' app', 'le', '店'])), [
      ('我们', 0),
      ('明天', 100),
      ('去。', 200),
      ('apple', 400),
      ('店', 600),
    ]);
  });

  test('playback words without pieces are spread by length', () {
    const segment = TranscriptSegment(
      id: 0,
      startMs: 1000,
      endMs: 2000,
      speaker: '',
      text: 'one two three four',
    );
    expect(timed(segment), [
      ('one', 1000),
      ('two', 1222),
      ('three', 1444),
      ('four', 1778),
    ]);
    expect(segmentWords(segment.copyWith(endMs: 1000)), isEmpty);
  });
}
