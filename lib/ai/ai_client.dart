import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Service that powers summaries, chat and transcript cleanup.
enum AiProvider {
  claude('Claude', 'https://platform.claude.com/settings/keys'),
  openAi('OpenAI', 'https://platform.openai.com/api-keys'),
  gemini('Gemini', 'https://aistudio.google.com/apikey'),
  deepSeek('DeepSeek', 'https://platform.deepseek.com/api_keys');

  const AiProvider(this.label, this.keyUrl);

  final String label;

  /// Where the user creates an API key.
  final String keyUrl;

  static AiProvider? parse(Object? value) {
    for (final provider in values) {
      if (provider.name == value) return provider;
    }
    return null;
  }
}

/// A model the user can choose in Settings.
abstract interface class AiModel {
  String get id;
  String get label;
}

T _parseModel<T extends AiModel>(List<T> models, Object? id) =>
    models.firstWhere((model) => model.id == id, orElse: () => models.first);

/// Claude models offered in Settings.
enum ClaudeModel implements AiModel {
  opus('claude-opus-5-6', 'Claude Opus 5.6 (recommended)'),
  fable('claude-fable-5-2', 'Claude Fable 5.2 (most capable, costs more)'),
  sonnet('claude-sonnet-5-6', 'Claude Sonnet 5.6 (cheaper)'),
  haiku('claude-haiku-5-5', 'Claude Haiku 5.5 (cheapest)');

  const ClaudeModel(this.id, this.label);

  @override
  final String id;
  @override
  final String label;

  static ClaudeModel parse(Object? value) => _parseModel(values, value);
}

/// OpenAI models offered in Settings.
enum OpenAiModel implements AiModel {
  sol('gpt-6.2-sol', 'GPT-6.2 Sol (recommended)'),
  astra('gpt-6.3-astra', 'GPT-6.3 Astra (most capable, costs more)'),
  terra('gpt-6.1-terra', 'GPT-6.1 Terra (cheaper)'),
  luna('gpt-6-luna', 'GPT-6 Luna (cheapest)');

  const OpenAiModel(this.id, this.label);

  @override
  final String id;
  @override
  final String label;

  static OpenAiModel parse(Object? value) => _parseModel(values, value);
}

/// Gemini models offered in Settings.
enum GeminiModel implements AiModel {
  helium('gemini-helium', 'Gemini Helium (recommended, has a free tier)'),
  hydrogen('gemini-4-hydrogen', 'Gemini Hydrogen (has a free tier)'),
  carbon('gemini-4-carbon', 'Gemini Carbon (most capable, costs more)'),
  neon('gemini-4-neon', 'Gemini Neon (in between)');

  const GeminiModel(this.id, this.label);

  @override
  final String id;
  @override
  final String label;

  static GeminiModel parse(Object? value) => _parseModel(values, value);
}

const String deepSeekModel = 'deepseek-flash';

/// The chosen AI service with its credentials.
class AiConfig {
  const AiConfig({
    this.provider = AiProvider.claude,
    this.claudeModel = ClaudeModel.opus,
    this.openAiModel = OpenAiModel.sol,
    this.geminiModel = GeminiModel.helium,
    this.claudeApiKey,
    this.openAiApiKey,
    this.geminiApiKey,
    this.deepSeekApiKey,
  });

  final AiProvider provider;
  final ClaudeModel claudeModel;
  final OpenAiModel openAiModel;
  final GeminiModel geminiModel;
  final String? claudeApiKey;
  final String? openAiApiKey;
  final String? geminiApiKey;
  final String? deepSeekApiKey;

  AiConfig withProvider(AiProvider provider) => _copy(provider: provider);

  /// Same settings with another model for the service that [model] belongs to.
  AiConfig withModel(AiModel model) => _copy(model: model);

  /// Same settings with the key for [provider] replaced; null removes it.
  AiConfig withKey(AiProvider provider, String? key) =>
      _copy(keyFor: provider, key: key);

  AiConfig _copy({
    AiProvider? provider,
    AiModel? model,
    AiProvider? keyFor,
    String? key,
  }) => AiConfig(
    provider: provider ?? this.provider,
    claudeModel: model is ClaudeModel ? model : claudeModel,
    openAiModel: model is OpenAiModel ? model : openAiModel,
    geminiModel: model is GeminiModel ? model : geminiModel,
    claudeApiKey: keyFor == AiProvider.claude ? key : claudeApiKey,
    openAiApiKey: keyFor == AiProvider.openAi ? key : openAiApiKey,
    geminiApiKey: keyFor == AiProvider.gemini ? key : geminiApiKey,
    deepSeekApiKey: keyFor == AiProvider.deepSeek ? key : deepSeekApiKey,
  );

  /// Key for the selected provider, or null when none is saved.
  String? get apiKey {
    final key = switch (provider) {
      AiProvider.claude => claudeApiKey,
      AiProvider.openAi => openAiApiKey,
      AiProvider.gemini => geminiApiKey,
      AiProvider.deepSeek => deepSeekApiKey,
    }?.trim();
    return key == null || key.isEmpty ? null : key;
  }

  bool get isConfigured => apiKey != null;

  /// The chosen model, or null for DeepSeek, where there is no choice.
  AiModel? get model => switch (provider) {
    AiProvider.claude => claudeModel,
    AiProvider.openAi => openAiModel,
    AiProvider.gemini => geminiModel,
    AiProvider.deepSeek => null,
  };

  List<AiModel> get models => switch (provider) {
    AiProvider.claude => ClaudeModel.values,
    AiProvider.openAi => OpenAiModel.values,
    AiProvider.gemini => GeminiModel.values,
    AiProvider.deepSeek => const [],
  };

  String get modelId => model?.id ?? deepSeekModel;

  String get missingKeyMessage =>
      'No ${provider.label} API key set. Add one in Settings.';

  /// Longest transcript part sent in one request. All but DeepSeek read a
  /// whole recording at once, which gives better summaries than merging parts.
  int get maxInputChars => switch (provider) {
    AiProvider.deepSeek => 40000,
    _ => 400000,
  };
}

/// Raised for any AI request failure, with a user-facing message.
class AiException implements Exception {
  const AiException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The service had no capacity for the request and did no work.
class _BusyException extends AiException {
  const _BusyException(super.message);
}

/// Sends one request to the configured provider and returns the reply's JSON
/// text. All but DeepSeek enforce [schema]; it only promises valid JSON, so
/// callers still validate the shape. [cachedSystem] is a large block, such as
/// the transcript, that repeats between requests.
Future<String> requestAiJson(
  http.Client client,
  AiConfig config, {
  required String system,
  required List<Map<String, String>> messages,
  required Map<String, dynamic> schema,
  String? cachedSystem,
  String effort = 'medium',
  double temperature = 0.1,
  Duration timeout = const Duration(seconds: 180),
}) async {
  final name = config.provider.label;
  final key = config.apiKey;
  if (key == null) throw AiException(config.missingKeyMessage);
  Future<String> send() => switch (config.provider) {
    AiProvider.claude => _requestClaude(
      client,
      config,
      key,
      system: system,
      cachedSystem: cachedSystem,
      messages: messages,
      schema: schema,
      effort: effort,
      timeout: timeout,
    ),
    AiProvider.openAi => _requestOpenAi(
      client,
      config,
      key,
      system: cachedSystem == null ? system : '$system\n\n$cachedSystem',
      messages: messages,
      schema: schema,
      effort: effort,
      timeout: timeout,
    ),
    AiProvider.gemini => _requestGemini(
      client,
      config,
      key,
      system: cachedSystem == null ? system : '$system\n\n$cachedSystem',
      messages: messages,
      schema: schema,
      effort: effort,
      timeout: timeout,
    ),
    AiProvider.deepSeek => _requestDeepSeek(
      client,
      key,
      system: cachedSystem == null ? system : '$system\n\n$cachedSystem',
      messages: messages,
      temperature: temperature,
      timeout: timeout,
    ),
  };
  final watch = Stopwatch()..start();
  try {
    try {
      return await send();
    } on _BusyException {
      // Busy spells are often short. After a long wait, asking again would
      // only keep the user waiting longer.
      if (watch.elapsed > const Duration(seconds: 30)) rethrow;
      await Future<void>.delayed(const Duration(seconds: 2));
      return await send();
    }
  } on AiException {
    rethrow;
  } on TimeoutException {
    throw AiException('$name request timed out. Please try again.');
  } on SocketException {
    throw AiException(
      'Could not reach $name. Check your connection and try again.',
    );
  } on http.ClientException {
    throw AiException(
      'Could not reach $name. Check your connection and try again.',
    );
  } catch (_) {
    throw AiException('$name returned an unexpected reply. Please try again.');
  }
}

/// Streams the reply so a long answer cannot hit an idle connection limit.
/// [timeout] is therefore the longest allowed silence, not the total time.
Future<String> _requestClaude(
  http.Client client,
  AiConfig config,
  String key, {
  required String system,
  required String? cachedSystem,
  required List<Map<String, String>> messages,
  required Map<String, dynamic> schema,
  required String effort,
  required Duration timeout,
}) async {
  // Haiku has no server-side fallback for declined requests.
  final fallback = config.claudeModel != ClaudeModel.haiku;
  final request =
      http.Request('POST', Uri.parse('https://api.anthropic.com/v1/messages'))
        ..headers.addAll({
          'content-type': 'application/json',
          'x-api-key': key,
          'anthropic-version': '2026-10-21',
          if (fallback) 'anthropic-beta': 'server-side-fallback-2026-07-01',
        })
        ..body = jsonEncode({
          'model': config.claudeModel.id,
          'max_tokens': 64000,
          'stream': true,
          if (fallback) 'fallbacks': 'default',
          'output_config': {
            'effort': effort,
            'format': {'type': 'json_schema', 'schema': schema},
          },
          'system': [
            {'type': 'text', 'text': system},
            if (cachedSystem != null)
              {
                'type': 'text',
                'text': cachedSystem,
                'cache_control': {'type': 'ephemeral'},
              },
          ],
          'messages': messages,
        });
  final text = StringBuffer();
  String? stopReason;
  var finished = false;
  await for (final event in _events(client, request, 'Claude', timeout)) {
    switch (event['type']) {
      case 'content_block_delta':
        final delta = event['delta'] as Map<String, dynamic>;
        if (delta['type'] == 'text_delta') text.write(delta['text']);
      case 'message_delta':
        stopReason =
            (event['delta'] as Map<String, dynamic>)['stop_reason'] as String?;
      case 'message_stop':
        finished = true;
    }
  }
  if (!finished) throw _interrupted('Claude');
  switch (stopReason) {
    case 'end_turn':
      return text.toString();
    case 'refusal':
      throw _declined('Claude');
    case 'max_tokens':
      throw _cutOff;
    default:
      throw _incomplete('Claude');
  }
}

const _cutOff = AiException('The reply was too long and got cut off.');

AiException _declined(String name) =>
    AiException('$name declined to answer this request.');

AiException _incomplete(String name) =>
    AiException('$name returned an incomplete reply. Please try again.');

AiException _interrupted(String name) =>
    AiException('The connection to $name was interrupted. Please try again.');

/// Sends [request] and yields the JSON events of the streamed reply.
Stream<Map<String, dynamic>> _events(
  http.Client client,
  http.Request request,
  String name,
  Duration timeout,
) async* {
  final response = await client.send(request).timeout(timeout);
  if (response.statusCode != 200) {
    final body = await response.stream.bytesToString().timeout(timeout);
    throw _httpException(name, response.statusCode, body);
  }
  final lines = response.stream
      .timeout(timeout)
      .transform(utf8.decoder)
      .transform(const LineSplitter());
  await for (final line in lines) {
    if (!line.startsWith('data:')) continue;
    final data = line.substring(5).trim();
    if (data == '[DONE]') return;
    final event = jsonDecode(data) as Map<String, dynamic>;
    final error = event['error'];
    if (error != null) {
      throw AiException(
        _withDetail(
          '$name stopped with an error.',
          error is Map ? error['message'] : null,
        ),
      );
    }
    yield event;
  }
}

Future<String> _requestOpenAi(
  http.Client client,
  AiConfig config,
  String key, {
  required String system,
  required List<Map<String, String>> messages,
  required Map<String, dynamic> schema,
  required String effort,
  required Duration timeout,
}) async {
  const name = 'OpenAI';
  final request =
      http.Request(
          'POST',
          Uri.parse('https://api.openai.com/v1/chat/completions'),
        )
        ..headers.addAll({
          'content-type': 'application/json',
          'authorization': 'Bearer $key',
        })
        ..body = jsonEncode({
          'model': config.openAiModel.id,
          'stream': true,
          // Do not keep recordings in the user's OpenAI logs.
          'store': false,
          'reasoning_effort': effort,
          'response_format': {
            'type': 'json_schema',
            'json_schema': {'name': 'reply', 'strict': true, 'schema': schema},
          },
          'messages': [
            {'role': 'system', 'content': system},
            ...messages,
          ],
        });
  final text = StringBuffer();
  var refused = false;
  String? finish;
  await for (final event in _events(client, request, name, timeout)) {
    final choices = event['choices'];
    if (choices is! List || choices.isEmpty) continue;
    final choice = choices.first as Map;
    final delta = choice['delta'];
    if (delta is Map) {
      text.write(delta['content'] ?? '');
      if (delta['refusal'] != null) refused = true;
    }
    finish = choice['finish_reason'] as String? ?? finish;
  }
  if (refused) throw _declined(name);
  return switch (finish) {
    'stop' => text.toString(),
    'length' => throw _cutOff,
    'content_filter' => throw _declined(name),
    null => throw _interrupted(name),
    _ => throw _incomplete(name),
  };
}

Future<String> _requestGemini(
  http.Client client,
  AiConfig config,
  String key, {
  required String system,
  required List<Map<String, String>> messages,
  required Map<String, dynamic> schema,
  required String effort,
  required Duration timeout,
}) async {
  const name = 'Gemini';
  final request =
      http.Request(
          'POST',
          Uri.parse(
            'https://generativelanguage.googleapis.com/v1beta/models/'
            '${config.geminiModel.id}:streamGenerateContent?alt=sse',
          ),
        )
        ..headers.addAll({
          'content-type': 'application/json',
          'x-goog-api-key': key,
        })
        ..body = jsonEncode({
          'store': false,
          'systemInstruction': {
            'parts': [
              {'text': system},
            ],
          },
          'contents': [
            for (final message in messages)
              {
                'role': message['role'] == 'assistant' ? 'model' : 'user',
                'parts': [
                  {'text': message['content']},
                ],
              },
          ],
          'generationConfig': {
            'thinkingConfig': {'thinkingLevel': effort.toUpperCase()},
            'responseFormat': {
              'text': {'mimeType': 'APPLICATION_JSON', 'schema': schema},
            },
          },
        });
  final text = StringBuffer();
  String? finish;
  await for (final event in _events(client, request, name, timeout)) {
    if ((event['promptFeedback'] as Map?)?['blockReason'] != null) {
      throw _declined(name);
    }
    final candidates = event['candidates'];
    if (candidates is! List || candidates.isEmpty) continue;
    final candidate = candidates.first as Map;
    final parts = (candidate['content'] as Map?)?['parts'];
    if (parts is List) {
      for (final part in parts) {
        if (part is Map && part['thought'] != true) {
          text.write(part['text'] ?? '');
        }
      }
    }
    finish = candidate['finishReason'] as String? ?? finish;
  }
  return switch (finish) {
    'STOP' => text.toString(),
    'MAX_TOKENS' => throw _cutOff,
    'SAFETY' ||
    'RECITATION' ||
    'BLOCKLIST' ||
    'PROHIBITED_CONTENT' ||
    'SPII' => throw _declined(name),
    null => throw _interrupted(name),
    _ => throw _incomplete(name),
  };
}

Future<String> _requestDeepSeek(
  http.Client client,
  String key, {
  required String system,
  required List<Map<String, String>> messages,
  required double temperature,
  required Duration timeout,
}) async {
  final response = await client
      .post(
        Uri.parse('https://api.deepseek.com/chat/completions'),
        headers: {
          'Authorization': 'Bearer $key',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'model': deepSeekModel,
          // Thinking is on by default and ignores `temperature`.
          'thinking': {'type': 'disabled'},
          'temperature': temperature,
          'response_format': {'type': 'json_object'},
          'messages': [
            {'role': 'system', 'content': system},
            ...messages,
          ],
        }),
      )
      .timeout(timeout);
  final body = utf8.decode(response.bodyBytes, allowMalformed: true);
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw _httpException('DeepSeek', response.statusCode, body);
  }
  final raw = jsonDecode(body) as Map<String, dynamic>;
  final choice = (raw['choices'] as List).first as Map;
  if (choice['finish_reason'] == 'length') {
    throw _cutOff;
  }
  return (choice['message'] as Map)['content'] as String? ?? '';
}

AiException _httpException(String name, int status, String body) {
  final message = _httpError(name, status, body);
  // 529 is Claude's status for the same thing.
  return status == 503 || status == 529
      ? _BusyException(message)
      : AiException(message);
}

String _httpError(String name, int status, String body) {
  Object? detail;
  Object? code;
  try {
    final error = (jsonDecode(body) as Map)['error'];
    if (error is Map) {
      detail = error['message'];
      code = error['code'];
    }
  } catch (_) {
    // Not JSON; the status code still explains the failure.
  }
  // OpenAI answers 429 when the credit is used up.
  if (code == 'insufficient_quota') status = 402;
  // A free limit of zero means the model is only for paid accounts.
  if (status == 429 &&
      body.contains('free_tier') &&
      RegExp(r'limit: 0\b').hasMatch(body)) {
    return 'This $name model is not free. Choose one with a free tier in '
        'Settings, or turn on billing in your $name account.';
  }
  // Gemini answers 400 to a wrong key.
  if (status == 400 && body.contains('API_KEY_INVALID')) status = 401;
  return _withDetail(switch (status) {
    401 => '$name rejected the API key. Check it in Settings.',
    402 => 'Your $name account is out of credit.',
    429 => '$name is limiting requests. Wait a moment and try again.',
    >= 500 => '$name is having problems (HTTP $status). Try again later.',
    _ => '$name API error (HTTP $status).',
  }, status == 401 ? null : detail);
}

String _withDetail(String message, Object? detail) {
  if (detail is! String || detail.trim().isEmpty) return message;
  final text = detail.trim();
  return '$message ${text.length > 200 ? '${text.substring(0, 200)}…' : text}';
}
