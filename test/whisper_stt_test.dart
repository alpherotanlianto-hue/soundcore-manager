import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ai/stt_types.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/ai/whisper_stt.dart';
import 'package:anker_recorder/audio/upload_audio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Map<String, Object> _seg(
  double start,
  double end,
  String text, {
  double silence = 0.01,
  double confidence = -0.2,
}) => {
  'start': start,
  'end': end,
  'text': text,
  'no_speech_prob': silence,
  'avg_logprob': confidence,
};

Map<String, Object> _word(String word, double start, double end) => {
  'word': word,
  'start': start,
  'end': end,
};

/// A WAV header followed by silence.
Future<File> _wav(Directory dir, String name, [int bytes = 400]) {
  final data = Uint8List(44 + bytes);
  data.setAll(0, ascii.encode('RIFF'));
  data.setAll(8, ascii.encode('WAVEfmt '));
  return File('${dir.path}/$name').writeAsBytes(data);
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('whisper'));
  tearDown(() => dir.delete(recursive: true));

  test('short segments are joined until a pause and keep word times', () {
    final built = buildWhisperSegments(
      [
        _seg(0.5, 2, ' Gaji lima juta.'),
        _seg(2.1, 3, ' Bukan lima puluh.'),
        _seg(6, 7, ' Next topic.'),
      ],
      [
        _word('Gaji', 0.5, 0.9),
        _word('lima', 1, 1.4),
        _word('juta', 1.5, 2),
        _word('Bukan', 2.1, 2.3),
        _word('lima', 2.4, 2.6),
        _word('puluh', 2.7, 3),
        _word('Next', 6, 6.3),
        _word('topic', 6.4, 7),
      ],
    );
    expect(
      [for (final s in built) s.text],
      ['Gaji lima juta. Bukan lima puluh.', 'Next topic.'],
    );
    expect((built[0].startMs, built[0].endMs), (500, 3000));
    expect([for (final s in built) s.id], [0, 1]);
    final shown = segmentWords(built[0]);
    expect(shown.map((w) => w.text).join(), built[0].text);
    expect(
      [for (final w in shown) w.startMs],
      [500, 1000, 1500, 2100, 2400, 2700],
    );
    expect(built[0].hasWordTimes, isTrue);
  });

  test('a long monologue is split and Chinese gets no spaces', () {
    final long = buildWhisperSegments([
      for (var i = 0; i < 30; i++)
        _seg(i * 3.0, i * 3 + 3.0, ' ${'word ' * 10}.'),
    ], []);
    expect(long.length, greaterThan(2));
    final chinese = buildWhisperSegments(
      [_seg(0, 1, '你好'), _seg(1, 2, '世界')],
      [_word('你好', 0, 1), _word('世界', 1, 2)],
    );
    expect(chinese.single.text, '你好世界');
    expect(segmentWords(chinese.single).map((w) => w.text), ['你好', '世界']);
  });

  test('text invented for silence is dropped with its words', () {
    final built = buildWhisperSegments(
      [
        _seg(0, 2, ' Thanks for watching!', silence: 0.9, confidence: -1.4),
        _seg(2, 3, ' Hello'),
      ],
      [_word('Thanks', 0, 1), _word('Hello', 2, 3)],
    );
    expect(built.single.text, 'Hello');
    expect(built.single.words.single.text, 'Hello');
  });

  test(
    'the request asks for words and segments, and the hint is optional',
    () async {
      final bodies = <String>[];
      final urls = <String>[];
      final service = WhisperSttService(
        client: MockClient((request) async {
          urls.add(request.url.toString());
          bodies.add(latin1.decode(request.bodyBytes));
          expect(request.headers['Authorization'], 'Bearer key');
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'text': 'Halo é',
                'segments': [_seg(0, 1, ' Halo é')],
                'words': [_word('Halo', 0, 0.5), _word('é', 0.5, 1)],
              }),
            ),
            200,
          );
        }),
      );
      final path = (await _wav(dir, '1.wav')).path;
      final stages = <SttFileStage>[];
      final result = await service.transcribePath(
        path,
        host: WhisperHost.groq,
        apiKey: 'key',
        language: 'id',
        onProgress: (p) => stages.add(p.stage),
      );
      await service.transcribePath(
        path,
        host: WhisperHost.openAi,
        apiKey: 'key',
      );
      expect(result.segments.single.text, 'Halo é');
      expect(result.text, contains('Halo é'));
      expect(stages.first, SttFileStage.preparing);
      expect(stages.last, SttFileStage.processing);
      expect(urls, [WhisperHost.groq.url, WhisperHost.openAi.url]);
      expect(bodies[0], contains('whisper-large-v3'));
      expect(bodies[1], contains('whisper-1'));
      expect('timestamp_granularities[]'.allMatches(bodies[0]), hasLength(2));
      expect(bodies[0], contains('name="language"'));
      expect(bodies[1], isNot(contains('name="language"')));
    },
  );

  test('a large recording is sent in parts with continuous times', () async {
    final big = await _wav(dir, 'big.wav', 3000);
    final parts = await Directory('${dir.path}/parts').create();
    final a = await _wav(parts, 'part000.ogg');
    final b = await _wav(parts, 'part001.ogg');
    var calls = 0;
    WhisperSttService service(Future<UploadParts?> Function(String) split) =>
        WhisperSttService(
          maxUploadBytes: 1000,
          split: split,
          client: MockClient((_) async {
            calls++;
            return http.Response(
              jsonEncode({
                'text': 'Part $calls',
                'segments': [_seg(1, 2, ' Part $calls')],
                'words': [_word('Part', 1, 1.5), _word('$calls', 1.5, 2)],
              }),
              200,
            );
          }),
        );
    final result = await service(
      (_) async => UploadParts([a.path, b.path], const Duration(hours: 1)),
    ).transcribePath(big.path, host: WhisperHost.groq, apiKey: 'k');
    expect([for (final s in result.segments) s.startMs], [1000, 3601000]);
    expect(result.segments.last.words.last.endMs, 3602000);
    expect(await parts.exists(), isFalse, reason: 'parts are cleaned up');

    await expectLater(
      service(
        (_) async => null,
      ).transcribePath(big.path, host: WhisperHost.groq, apiKey: 'k'),
      throwsA(isA<WhisperException>()),
    );
    expect(calls, 2);
  });

  test('failures explain what to do', () async {
    final path = (await _wav(dir, '2.wav')).path;
    Future<String> message(int status, [String body = '{}']) async {
      try {
        await WhisperSttService(
          client: MockClient((_) async => http.Response(body, status)),
        ).transcribePath(path, host: WhisperHost.openAi, apiKey: 'k');
      } on WhisperException catch (e) {
        return e.message;
      }
      return 'no error';
    }

    expect(await message(401), contains('rejected the API key'));
    expect(await message(404), contains('no longer offers'));
    expect(await message(429), contains('limiting'));
    expect(
      await message(429, '{"error":{"code":"insufficient_quota"}}'),
      contains('out of credit'),
    );
    expect(await message(200, 'not json'), contains('unexpected reply'));
  });
}
