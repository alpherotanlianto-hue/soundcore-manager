import 'dart:convert';

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _schema = {
  'type': 'object',
  'properties': {
    'answer': {'type': 'string'},
  },
  'required': ['answer'],
  'additionalProperties': false,
};

http.Response _sse(List<Object> events, {bool done = false}) =>
    http.Response.bytes(
      utf8.encode(
        [
          for (final e in events) 'data: ${jsonEncode(e)}\r\n\r\n',
          if (done) 'data: [DONE]\n\n',
        ].join(),
      ),
      200,
    );

Map<String, Object?> _gpt(String? content, {String? finish, String? refusal}) =>
    {
      'choices': [
        {
          'delta': {'content': ?content, 'refusal': ?refusal},
          'finish_reason': finish,
        },
      ],
    };

Map<String, Object?> _gemini(
  String text, {
  String? finish,
  bool thought = false,
}) => {
  'candidates': [
    {
      'content': {
        'parts': [
          {'text': text, if (thought) 'thought': true},
        ],
      },
      'finishReason': ?finish,
    },
  ],
};

Future<String> _ask(AiConfig config, http.Client client) => requestAiJson(
  client,
  config,
  system: 'Rules',
  cachedSystem: 'Transcript 你好',
  messages: const [
    {'role': 'user', 'content': 'A'},
    {'role': 'assistant', 'content': 'B'},
    {'role': 'user', 'content': 'C'},
  ],
  schema: _schema,
  effort: 'low',
);

Matcher _fails(String text) => throwsA(
  isA<AiException>().having((e) => e.message, 'message', contains(text)),
);

void main() {
  const openAi = AiConfig(provider: AiProvider.openAi, openAiApiKey: 'ok');
  const gemini = AiConfig(provider: AiProvider.gemini, geminiApiKey: 'gk');

  test('OpenAI gets the schema and its streamed reply is joined', () async {
    late http.Request sent;
    final reply = await _ask(
      openAi.withModel(OpenAiModel.luna),
      MockClient((request) async {
        sent = request;
        return _sse([
          _gpt('{"answer":'),
          _gpt('"你好"}'),
          _gpt(null, finish: 'stop'),
          {'choices': <Object>[], 'usage': <String, Object>{}},
        ], done: true);
      }),
    );
    expect(jsonDecode(reply), {'answer': '你好'});
    expect(sent.url.toString(), 'https://api.openai.com/v1/chat/completions');
    expect(sent.headers['authorization'], 'Bearer ok');
    final body = jsonDecode(sent.body) as Map;
    expect(body['model'], 'gpt-6-luna');
    expect(body['store'], false);
    expect(body['reasoning_effort'], 'low');
    // Reasoning models refuse a custom temperature.
    expect(body.containsKey('temperature'), isFalse);
    final format = body['response_format'] as Map;
    expect((format['json_schema'] as Map)['schema'], _schema);
    expect((format['json_schema'] as Map)['strict'], true);
    expect(
      [for (final m in body['messages'] as List) (m as Map)['role']],
      ['system', 'user', 'assistant', 'user'],
    );
    expect(
      ((body['messages'] as List).first as Map)['content'],
      contains('你好'),
    );
  });

  test('Gemini gets the schema and its thoughts are left out', () async {
    late http.Request sent;
    final reply = await _ask(
      gemini,
      MockClient((request) async {
        sent = request;
        return _sse([
          _gemini('thinking', thought: true),
          _gemini('{"answer":'),
          _gemini('"yes"}', finish: 'STOP'),
        ]);
      }),
    );
    expect(jsonDecode(reply), {'answer': 'yes'});
    expect(
      sent.url.toString(),
      'https://generativelanguage.googleapis.com/v1beta/models/'
      'gemini-helium:streamGenerateContent?alt=sse',
    );
    // The key belongs in a header, not in the address.
    expect(sent.headers['x-goog-api-key'], 'gk');
    final body = jsonDecode(sent.body) as Map;
    expect(
      [for (final m in body['contents'] as List) (m as Map)['role']],
      ['user', 'model', 'user'],
    );
    final config = body['generationConfig'] as Map;
    expect(config['thinkingConfig'], {'thinkingLevel': 'LOW'});
    expect(config['responseFormat'], {
      'text': {'mimeType': 'APPLICATION_JSON', 'schema': _schema},
    });
  });

  test('cut off, declined and interrupted replies are errors', () async {
    Future<String> gpt(List<Object> events) =>
        _ask(openAi, MockClient((_) async => _sse(events)));
    await expectLater(gpt([_gpt('{', finish: 'length')]), _fails('cut off'));
    await expectLater(
      gpt([_gpt(null, refusal: 'No'), _gpt(null, finish: 'stop')]),
      _fails('declined'),
    );
    await expectLater(gpt([_gpt('{')]), _fails('interrupted'));
    await expectLater(
      gpt([
        {
          'error': {'message': 'Overloaded'},
        },
      ]),
      _fails('Overloaded'),
    );

    Future<String> gem(List<Object> events) =>
        _ask(gemini, MockClient((_) async => _sse(events)));
    await expectLater(
      gem([_gemini('{', finish: 'MAX_TOKENS')]),
      _fails('cut off'),
    );
    await expectLater(gem([_gemini('', finish: 'SAFETY')]), _fails('declined'));
    await expectLater(
      gem([
        {
          'promptFeedback': {'blockReason': 'OTHER'},
        },
      ]),
      _fails('declined'),
    );
    await expectLater(gem([_gemini('{')]), _fails('interrupted'));
  });

  test('wrong keys and empty accounts are explained', () async {
    Future<String> answer(AiConfig config, int status, Object error) => _ask(
      config,
      MockClient(
        (_) async => http.Response(jsonEncode({'error': error}), status),
      ),
    );
    await expectLater(
      answer(openAi, 401, {'message': 'Incorrect API key provided: ok'}),
      _fails('OpenAI rejected the API key'),
    );
    await expectLater(
      answer(openAi, 429, {'code': 'insufficient_quota', 'message': 'x'}),
      _fails('out of credit'),
    );
    await expectLater(
      answer(openAi, 429, {'message': 'x'}),
      _fails('limiting'),
    );
    await expectLater(
      answer(gemini, 400, {
        'code': 400,
        'message': 'API key not valid.',
        'details': [
          {'reason': 'API_KEY_INVALID'},
        ],
      }),
      _fails('Gemini rejected the API key'),
    );
    await expectLater(
      _ask(
        gemini.withKey(AiProvider.gemini, null),
        MockClient((_) => fail('sent')),
      ),
      _fails('No Gemini API key'),
    );
  });

  test('a busy service is asked once more, other errors are not', () async {
    var calls = 0;
    Future<String> run(List<int> statuses) {
      calls = 0;
      return _ask(
        gemini,
        MockClient((_) async {
          final status = statuses[calls++];
          return status == 200
              ? _sse([_gemini('{"answer":"ok"}', finish: 'STOP')])
              : http.Response('{"error":{"message":"High demand"}}', status);
        }),
      );
    }

    expect(jsonDecode(await run([503, 200])), {'answer': 'ok'});
    await expectLater(run([503, 503]), _fails('having problems'));
    expect(calls, 2);
    await expectLater(run([429]), _fails('limiting'));
    await expectLater(run([500]), _fails('having problems'));
    expect(calls, 1);
  });

  test('a paid model on a free Gemini key says so', () async {
    Future<String> quota(int limit) => _ask(
      gemini.withModel(GeminiModel.neon),
      MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {
              'code': 429,
              'message':
                  'Quota exceeded for metric: generate_content_free_tier_'
                  'requests, limit: $limit, model: gemini-4-neon',
            },
          }),
          429,
        ),
      ),
    );
    await expectLater(quota(0), _fails('is not free'));
    await expectLater(quota(20), _fails('limiting'));
  });

  test('changing one service keeps the settings of the others', () {
    final config = const AiConfig(deepSeekApiKey: 'd', claudeApiKey: 'c')
        .withProvider(AiProvider.gemini)
        .withKey(AiProvider.gemini, 'g')
        .withModel(GeminiModel.neon)
        .withModel(OpenAiModel.astra);
    expect(config.modelId, 'gemini-4-neon');
    expect(config.apiKey, 'g');
    expect(config.withProvider(AiProvider.openAi).modelId, 'gpt-6.3-astra');
    expect(config.withProvider(AiProvider.deepSeek).apiKey, 'd');
    expect(config.withKey(AiProvider.claude, null).claudeApiKey, isNull);
    expect(config.withKey(AiProvider.claude, null).deepSeekApiKey, 'd');
  });
}
