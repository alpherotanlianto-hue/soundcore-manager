import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Service that powers summaries, chat and transcript cleanup.
enum AiProvider {
  claude('Claude'),
  deepSeek('DeepSeek');

  const AiProvider(this.label);

  final String label;

  static AiProvider? parse(Object? value) {
    for (final provider in values) {
      if (provider.name == value) return provider;
    }
    return null;
  }
}

/// Claude models offered in Settings.
enum ClaudeModel {
  opus('claude-opus-5-6', 'Claude Opus 5.6 (recommended)'),
  fable('claude-fable-5-2', 'Claude Fable 5.2 (most capable, costs more)'),
  sonnet('claude-sonnet-5-6', 'Claude Sonnet 5.6 (cheaper)'),
  haiku('claude-haiku-5-5', 'Claude Haiku 5.5 (cheapest)');

  const ClaudeModel(this.id, this.label);

  final String id;
  final String label;

  static ClaudeModel parse(Object? value) => values.firstWhere(
    (model) => model.id == value,
    orElse: () => ClaudeModel.opus,
  );
}

const String deepSeekModel = 'deepseek-flash';

/// The chosen AI service with its credentials.
class AiConfig {
  const AiConfig({
    this.provider = AiProvider.claude,
    this.claudeModel = ClaudeModel.opus,
    this.claudeApiKey,
    this.deepSeekApiKey,
  });

  final AiProvider provider;
  final ClaudeModel claudeModel;
  final String? claudeApiKey;
  final String? deepSeekApiKey;

  /// Key for the selected provider, or null when none is saved.
  String? get apiKey {
    final key = switch (provider) {
      AiProvider.claude => claudeApiKey,
      AiProvider.deepSeek => deepSeekApiKey,
    }?.trim();
    return key == null || key.isEmpty ? null : key;
  }

  bool get isConfigured => apiKey != null;

  String get modelId => switch (provider) {
    AiProvider.claude => claudeModel.id,
    AiProvider.deepSeek => deepSeekModel,
  };

  String get missingKeyMessage =>
      'No ${provider.label} API key set. Add one in Settings.';

  /// Longest transcript part sent in one request. Claude reads a whole
  /// recording at once, which gives better summaries than merging parts.
  int get maxInputChars => switch (provider) {
    AiProvider.claude => 400000,
    AiProvider.deepSeek => 40000,
  };
}

/// Raised for any AI request failure, with a user-facing message.
class AiException implements Exception {
  const AiException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Sends one request to the configured provider and returns the reply's JSON
/// text. [schema] is enforced by Claude; DeepSeek only promises valid JSON, so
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
  try {
    return await switch (config.provider) {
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
      AiProvider.deepSeek => _requestDeepSeek(
        client,
        key,
        system: cachedSystem == null ? system : '$system\n\n$cachedSystem',
        messages: messages,
        temperature: temperature,
        timeout: timeout,
      ),
    };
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
  final response = await client.send(request).timeout(timeout);
  if (response.statusCode != 200) {
    final body = await response.stream.bytesToString().timeout(timeout);
    throw AiException(_httpError('Claude', response.statusCode, body));
  }

  final text = StringBuffer();
  String? stopReason;
  var finished = false;
  final lines = response.stream
      .timeout(timeout)
      .transform(utf8.decoder)
      .transform(const LineSplitter());
  await for (final line in lines) {
    if (!line.startsWith('data:')) continue;
    final event = jsonDecode(line.substring(5)) as Map<String, dynamic>;
    switch (event['type']) {
      case 'content_block_delta':
        final delta = event['delta'] as Map<String, dynamic>;
        if (delta['type'] == 'text_delta') text.write(delta['text']);
      case 'message_delta':
        stopReason =
            (event['delta'] as Map<String, dynamic>)['stop_reason'] as String?;
      case 'message_stop':
        finished = true;
      case 'error':
        final error = event['error'];
        throw AiException(
          _withDetail(
            'Claude stopped with an error.',
            error is Map ? error['message'] : null,
          ),
        );
    }
  }
  if (!finished) {
    throw const AiException(
      'The connection to Claude was interrupted. Please try again.',
    );
  }
  switch (stopReason) {
    case 'end_turn':
      return text.toString();
    case 'refusal':
      throw const AiException('Claude declined to answer this request.');
    case 'max_tokens':
      throw const AiException('The reply was too long and got cut off.');
    default:
      throw const AiException(
        'Claude returned an incomplete reply. Please try again.',
      );
  }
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
    throw AiException(_httpError('DeepSeek', response.statusCode, body));
  }
  final raw = jsonDecode(body) as Map<String, dynamic>;
  final choice = (raw['choices'] as List).first as Map;
  if (choice['finish_reason'] == 'length') {
    throw const AiException('The reply was too long and got cut off.');
  }
  return (choice['message'] as Map)['content'] as String? ?? '';
}

String _httpError(String name, int status, String body) {
  Object? detail;
  try {
    final error = (jsonDecode(body) as Map)['error'];
    if (error is Map) detail = error['message'];
  } catch (_) {
    // Not JSON; the status code still explains the failure.
  }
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
