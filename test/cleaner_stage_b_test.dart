import 'dart:convert';

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/transcript_cleaner.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response _response(List<Map<String, dynamic>> corrections) => http.Response(
  jsonEncode({
    'choices': [
      {
        'message': {
          'content': jsonEncode({'corrections': corrections}),
        },
      },
    ],
  }),
  200,
);

void main() {
  const config = AiConfig(provider: AiProvider.deepSeek, deepSeekApiKey: 'k');
  const original = [
    TranscriptSegment(
      id: 0,
      startMs: 0,
      endMs: 1000,
      speaker: '1',
      text: 'I herd the result',
    ),
    TranscriptSegment(
      id: 1,
      startMs: 1000,
      endMs: 2000,
      speaker: '2',
      text: 'Good',
    ),
  ];

  Future<List<TranscriptSegment>> clean(
    http.Response response, [
    List<TranscriptSegment> segments = original,
  ]) => cleanSegmentsWithAi(
    segments,
    config: config,
    client: MockClient((_) async => response),
  );

  test('applies corrections and keeps everything else', () async {
    final cleaned = await clean(
      _response([
        {'id': 0, 'text': 'I heard the result'},
      ]),
    );
    expect(cleaned.map((s) => s.text), ['I heard the result', 'Good']);
    expect(cleaned[0].startMs, 0);
    expect(cleaned[0].endMs, 1000);
    expect(cleaned[0].speaker, '1');
  });

  test('ignores unknown ids and empty text', () async {
    final cleaned = await clean(
      _response([
        {'id': 99, 'text': 'changed'},
        {'id': 1, 'text': ' '},
      ]),
    );
    expect(cleaned.map((s) => s.text), ['I herd the result', 'Good']);
  });

  test('returns input unchanged on HTTP error', () async {
    final cleaned = await clean(http.Response('err', 500));
    expect(cleaned.map((s) => s.text), ['I herd the result', 'Good']);
  });

  test('long transcripts are split and a failed part keeps its text', () async {
    final long = [
      for (var i = 0; i < 3; i++)
        original[0].copyWith(text: '$i ${'x' * 8000}'),
    ];
    final segments = [
      for (var i = 0; i < 3; i++)
        TranscriptSegment(
          id: i,
          startMs: i,
          endMs: i + 1,
          speaker: '1',
          text: long[i].text,
        ),
    ];
    var calls = 0;
    final cleaned = await cleanSegmentsWithAi(
      segments,
      config: config,
      client: MockClient((_) async {
        final id = calls++;
        return id == 1
            ? http.Response('err', 500)
            : _response([
                {'id': id, 'text': 'fixed'},
              ]);
      }),
    );
    expect(calls, 3);
    expect(cleaned[0].text, 'fixed');
    expect(cleaned[1].text, segments[1].text);
    expect(cleaned[2].text, 'fixed');
  });
}
