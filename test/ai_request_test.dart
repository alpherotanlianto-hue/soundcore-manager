import 'dart:convert';

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/chat_service.dart';
import 'package:anker_recorder/ai/summary_service.dart';
import 'package:anker_recorder/ai/transcript_cleaner.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _segments = [
  TranscriptSegment(id: 0, startMs: 0, endMs: 1, speaker: '1', text: 'Hi'),
];

/// Claude's event stream for [json], split across two text deltas.
http.Response _claudeStream(
  Object json, {
  String stopReason = 'end_turn',
  bool finished = true,
}) {
  final text = jsonEncode(json);
  final middle = text.length ~/ 2;
  final events = [
    {'type': 'message_start', 'message': <String, Object>{}},
    {
      'type': 'content_block_delta',
      'delta': {'type': 'thinking_delta', 'thinking': 'ignored'},
    },
    for (final part in [text.substring(0, middle), text.substring(middle)])
      {
        'type': 'content_block_delta',
        'delta': {'type': 'text_delta', 'text': part},
      },
    {
      'type': 'message_delta',
      'delta': {'stop_reason': stopReason},
    },
    if (finished) {'type': 'message_stop'},
  ];
  return http.Response.bytes(
    utf8.encode([
      for (final e in events) 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n',
    ].join()),
    200,
  );
}

Future<ChatReply> _ask(http.Client client, AiConfig config) =>
    (ChatService(client: client)..config = config).ask(
      transcript: 'Ana: 你好',
      history: const [
        ChatMessage(role: 'user', content: 'Earlier'),
        ChatMessage(role: 'assistant', content: 'Reply'),
      ],
      question: 'Q',
    );

void main() {
  const claude = AiConfig(claudeApiKey: 'claude-key');
  const deepSeek = AiConfig(
    provider: AiProvider.deepSeek,
    deepSeekApiKey: 'k',
  );

  test('every DeepSeek call uses the current model without thinking', () async {
    final bodies = <Map<String, dynamic>>[];
    final client = MockClient((request) async {
      bodies.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response('{}', 500);
    });
    await cleanSegmentsWithAi(_segments, config: deepSeek, client: client);
    await expectLater(_ask(client, deepSeek), throwsA(isA<ChatException>()));
    await expectLater(
      (SummaryService(client: client)..config = deepSeek).summarize(
        segments: _segments,
        template: SummaryTemplate.general,
      ),
      throwsA(isA<SummaryException>()),
    );
    expect(bodies, hasLength(3));
    for (final body in bodies) {
      expect(body['model'], 'deepseek-flash');
      expect(body['thinking'], {'type': 'disabled'});
    }
  });

  http.Response deepSeekReply(String? content) => http.Response.bytes(
    utf8.encode(
      jsonEncode({
        'choices': [
          {
            'finish_reason': 'stop',
            'message': {'content': content},
          },
        ],
      }),
    ),
    200,
  );

  test('earlier answers are sent back as the JSON the model must write', () async {
    late Map<String, dynamic> body;
    final client = MockClient((request) async {
      body = jsonDecode(request.body) as Map<String, dynamic>;
      return deepSeekReply('{"answer": "ok", "memory_edits": []}');
    });
    await _ask(client, deepSeek);
    final messages = (body['messages'] as List).cast<Map>();
    expect(messages[1]['content'], 'Earlier');
    expect(jsonDecode(messages[2]['content'] as String), {
      'answer': 'Reply',
      'memory_edits': <Object>[],
    });
    expect(messages[3]['content'], 'Q');
  });

  test('chat retries empty replies and accepts a plain answer', () async {
    final replies = <String?>[null, '  ', 'Yes, **5%**.'];
    final client = MockClient((_) async => deepSeekReply(replies.removeAt(0)));
    expect((await _ask(client, deepSeek)).answer, 'Yes, **5%**.');
    expect(replies, isEmpty);

    final broken = MockClient((_) async => deepSeekReply('{"answer": "cut'));
    await expectLater(_ask(broken, deepSeek), throwsA(isA<ChatException>()));
  });

  test('Claude chat sends a valid request and reads the stream', () async {
    late http.Request sent;
    final client = MockClient((request) async {
      sent = request;
      return _claudeStream({
        'answer': '你好 means hello',
        'memory_edits': [
          {'find': 'Ana', 'replace': 'Anna'},
        ],
      });
    });
    final reply = await _ask(client, claude);
    expect(reply.answer, '你好 means hello');
    expect(reply.memoryEdits.single.replace, 'Anna');

    expect(sent.url.toString(), 'https://api.anthropic.com/v1/messages');
    expect(sent.headers['x-api-key'], 'claude-key');
    expect(sent.headers['anthropic-version'], '2026-10-21');
    final body = jsonDecode(sent.body) as Map<String, dynamic>;
    expect(body['model'], 'claude-opus-5-6');
    // Current Claude models reject these with HTTP 400.
    expect(body.keys, isNot(contains('temperature')));
    expect(body.keys, isNot(contains('thinking')));
    expect((body['messages'] as List).map((m) => m['role']), [
      'user',
      'assistant',
      'user',
    ]);
    final transcriptBlock = (body['system'] as List).last as Map;
    expect(transcriptBlock['text'], contains('Ana: 你好'));
    expect(transcriptBlock['cache_control'], {'type': 'ephemeral'});
  });

  test('server-side fallback is sent except to Haiku', () async {
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      return _claudeStream({'answer': 'ok', 'memory_edits': <Object>[]});
    });
    for (final model in ClaudeModel.values) {
      await _ask(client, AiConfig(claudeModel: model, claudeApiKey: 'k'));
      final body = jsonDecode(requests.last.body) as Map;
      expect(body['model'], model.id);
      expect(body.containsKey('fallbacks'), model != ClaudeModel.haiku);
      expect(
        requests.last.headers.containsKey('anthropic-beta'),
        model != ClaudeModel.haiku,
      );
    }
  });

  test('Claude failures explain what to do', () async {
    Future<void> expectMessage(http.Response response, String message) =>
        expectLater(
          _ask(MockClient((_) async => response), claude),
          throwsA(
            isA<ChatException>().having(
              (e) => e.message,
              'message',
              contains(message),
            ),
          ),
        );
    const answer = {'answer': 'partial', 'memory_edits': <Object>[]};
    await expectMessage(http.Response('{}', 401), 'rejected the API key');
    await expectMessage(
      http.Response(
        jsonEncode({
          'error': {'message': 'Your credit balance is too low'},
        }),
        400,
      ),
      'credit balance is too low',
    );
    await expectMessage(
      _claudeStream(answer, stopReason: 'refusal'),
      'declined',
    );
    await expectMessage(
      _claudeStream(answer, stopReason: 'schema_enforcement_failed'),
      'incomplete',
    );
    await expectMessage(_claudeStream(answer, finished: false), 'interrupted');
    await expectLater(
      _ask(MockClient((_) async => fail('sent')), const AiConfig()),
      throwsA(isA<ChatException>()),
    );
  });

  test('Claude summarizes a long recording in one pass with names', () async {
    final prompts = <String>[];
    final client = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      prompts.add((body['messages'] as List).single['content'] as String);
      return _claudeStream(
        prompts.length == 1
            ? {
                'summary': 'S',
                'keyPoints': ['K'],
                'contentSections': <Object>[],
                'decisions': <Object>[],
                'actions': [
                  {
                    'task': 'Ship',
                    'owner': 'Ana',
                    'due_date': null,
                    'evidence': 'Ana will ship it',
                  },
                ],
                'uncertainties': <Object>[],
                'tables': <Object>[],
                'charts': <Object>[],
              }
            : {'title': 'Shipping plan'},
      );
    });
    final summary = await (SummaryService(client: client)..config = claude)
        .summarize(
          segments: [
            for (var i = 0; i < 400; i++)
              TranscriptSegment(
                id: i,
                startMs: i,
                endMs: i + 1,
                speaker: '1',
                text: 'Ana will ship it ${'word ' * 20}',
              ),
          ],
          speakerNames: const {'1': 'Ben'},
          template: SummaryTemplate.meeting,
        );
    expect(prompts, hasLength(2)); // One summary, one title.
    expect(prompts.first, startsWith('[0] Ben: '));
    expect(summary.title, 'Shipping plan');
    expect(summary.actions.single.owner, 'Ana');
  });

  test('speaker labels prefer the name the user assigned', () {
    expect(speakerLabel('1', const {'1': 'Ana'}), 'Ana');
    expect(speakerLabel('2', const {'1': 'Ana'}), 'Speaker 2');
    expect(speakerLabel(''), '');
  });
}
