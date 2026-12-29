import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../audio/ogg_opus.dart';
import '../audio/upload_audio.dart';
import 'progress_multipart.dart';
import 'stt_types.dart';
import 'transcript_segment.dart';

/// Company that runs Whisper. Both take the same request.
enum WhisperHost {
  groq(
    'Groq',
    'https://api.groq.com/openai/v1/audio/transcriptions',
    'whisper-large-v3',
  ),

  /// OpenAI switches `whisper-1` off on 26 February 2027. Its replacement
  /// gives no word times, which following along during playback needs.
  openAi(
    'OpenAI',
    'https://api.openai.com/v1/audio/transcriptions',
    'whisper-1',
  );

  const WhisperHost(this.label, this.url, this.model);

  final String label;
  final String url;
  final String model;

  static WhisperHost parse(Object? value) => values.firstWhere(
    (host) => host.name == value,
    orElse: () => WhisperHost.groq,
  );
}

/// A Whisper failure with a message for the user.
class WhisperException implements Exception {
  const WhisperException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Transcribes finished recordings with Whisper. It gives word times but does
/// not tell speakers apart, and has no live mode.
class WhisperSttService {
  WhisperSttService({
    http.Client? client,
    this.maxUploadBytes = 24 * 1024 * 1024,
    this.split = splitForUpload,
  }) : _client = client ?? http.Client();

  final http.Client _client;

  /// Both hosts refuse files over 25 MB.
  final int maxUploadBytes;
  final Future<UploadParts?> Function(String path) split;

  Future<SttResult> transcribePath(
    String path, {
    required WhisperHost host,
    required String apiKey,
    String? language,
    SttFileProgressCallback? onProgress,
  }) async {
    onProgress?.call(const SttFileProgress(SttFileStage.preparing));
    final playable = await OggOpus.ensurePlayable(path);
    final file = File(playable);
    if (!await file.exists() || await file.length() < 64) {
      throw const WhisperException(
        'The recording is too short or damaged to transcribe.',
      );
    }
    final segments = <Map>[];
    final words = <Map>[];
    final texts = <String>[];

    Future<void> send(String part, Duration offset) async {
      final json = await _request(
        part,
        host: host,
        apiKey: apiKey,
        language: language,
        onProgress: onProgress,
      );
      final seconds = offset.inMilliseconds / 1000;
      segments.addAll(_shifted(json['segments'], seconds));
      words.addAll(_shifted(json['words'], seconds));
      final text = '${json['text'] ?? ''}'.trim();
      if (text.isNotEmpty) texts.add(text);
    }

    final upload = await compressForUpload(playable);
    try {
      if (await File(upload.path).length() <= maxUploadBytes) {
        await send(upload.path, Duration.zero);
      } else {
        final parts = await split(upload.path);
        if (parts == null) {
          throw const WhisperException(
            'This recording is too large for Whisper. Use Soniox for it.',
          );
        }
        try {
          for (final (i, part) in parts.paths.indexed) {
            await send(part, parts.length * i);
          }
        } finally {
          await parts.dispose();
        }
      }
    } finally {
      await upload.dispose();
    }
    final built = buildWhisperSegments(segments, words);
    // With segments present, an empty result means they were all noise.
    final text = segments.isEmpty && built.isEmpty
        ? texts.join('\n')
        : renderSegmentsText(built);
    return SttResult(
      text: normalizeSttText(text),
      sourcePath: path,
      language: language,
      segments: built,
    );
  }

  Future<Map<String, dynamic>> _request(
    String path, {
    required WhisperHost host,
    required String apiKey,
    required String? language,
    required SttFileProgressCallback? onProgress,
  }) async {
    final bytes = await File(path).readAsBytes();
    final name = path.split(RegExp(r'[/\\]')).last;
    final request = http.MultipartRequest('POST', Uri.parse(host.url))
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..fields.addAll({
        'model': host.model,
        'response_format': 'verbose_json',
        'timestamp_granularities[]': 'word',
        if (language != null && language.isNotEmpty && language != 'auto')
          'language': language,
      })
      // A field name can only be used once in `fields`.
      ..files.add(
        http.MultipartFile.fromString('timestamp_granularities[]', 'segment'),
      )
      ..files.add(
        multipartFileWithProgress(
          field: 'file',
          bytes: bytes,
          filename: name.endsWith('.ogg') || OggOpus.isWav(bytes)
              ? name
              : '$name.ogg',
          onProgress: (sent, total) => onProgress?.call(
            sent < total
                ? SttFileProgress(
                    SttFileStage.uploading,
                    uploadedBytes: sent,
                    totalBytes: total,
                  )
                : const SttFileProgress(SttFileStage.processing),
          ),
        ),
      );
    debugPrint('[Whisper] ${host.name} upload ${bytes.length}B');
    try {
      // Slow mobile upload (about 40 KB/s) plus the transcription itself.
      final timeout = Duration(seconds: 300 + bytes.length ~/ 40000);
      final response = await http.Response.fromStream(
        await _client.send(request).timeout(timeout),
      ).timeout(timeout);
      final body = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (response.statusCode != 200) {
        throw WhisperException(_httpError(host, response.statusCode, body));
      }
      return jsonDecode(body) as Map<String, dynamic>;
    } on WhisperException {
      rethrow;
    } on TimeoutException {
      throw WhisperException('${host.label} took too long. Please try again.');
    } on FormatException {
      throw WhisperException(
        '${host.label} returned an unexpected reply. Please try again.',
      );
    } on Exception {
      throw WhisperException(
        'Could not reach ${host.label}. Check your connection and try again.',
      );
    }
  }

  void dispose() => _client.close();
}

String _httpError(WhisperHost host, int status, String body) {
  final name = host.label;
  Object? code;
  try {
    code = ((jsonDecode(body) as Map)['error'] as Map)['code'];
  } catch (_) {
    // Not JSON; the status code still explains the failure.
  }
  // OpenAI answers 429 when the credit is used up.
  if (code == 'insufficient_quota') status = 402;
  return switch (status) {
    401 => '$name rejected the API key. Check it in Settings.',
    402 => 'Your $name account is out of credit.',
    404 || 410 =>
      '$name no longer offers this Whisper model. Choose another service in '
          'Settings.',
    413 => 'This recording is too large for $name.',
    429 => '$name is limiting requests. Wait a while and try again.',
    >= 500 => '$name is having problems (HTTP $status). Try again later.',
    _ => '$name could not transcribe this recording (HTTP $status).',
  };
}

Iterable<Map> _shifted(Object? items, double seconds) sync* {
  if (items is! List) return;
  for (final item in items) {
    if (item is! Map || item['start'] is! num || item['end'] is! num) continue;
    yield {
      ...item,
      'start': (item['start'] as num) + seconds,
      'end': (item['end'] as num) + seconds,
    };
  }
}

int _ms(Object? seconds) => ((seconds as num) * 1000).round();

/// Joins Whisper's short segments into paragraphs, starting a new one after a
/// pause or when the text gets long, and gives each its timed words.
/// [segments] and [words] use seconds, in order of time.
List<TranscriptSegment> buildWhisperSegments(
  List<Map> segments,
  List<Map> words,
) {
  const pauseMs = 1500;
  const longText = 500;
  final result = <TranscriptSegment>[];
  final text = StringBuffer();
  var paragraphWords = <TranscriptWord>[];
  var startMs = 0;
  var endMs = 0;

  void flush() {
    final joined = text.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    if (joined.isNotEmpty) {
      result.add(
        TranscriptSegment(
          id: result.length,
          startMs: startMs,
          endMs: endMs,
          speaker: '',
          text: joined,
          words: paragraphWords,
        ),
      );
    }
    text.clear();
    paragraphWords = [];
  }

  var next = 0;
  for (final (i, segment) in segments.indexed) {
    final from = _ms(segment['start']);
    final to = _ms(segment['end']);
    // The last segment takes whatever words are left.
    final until = i + 1 < segments.length
        ? _ms(segments[i + 1]['start'])
        : null;
    final own = <TranscriptWord>[];
    while (next < words.length &&
        (until == null || _ms(words[next]['start']) < until)) {
      final word = words[next++];
      own.add(
        TranscriptWord(
          text: '${word['word'] ?? ''}'.trim(),
          startMs: _ms(word['start']),
          endMs: _ms(word['end']),
        ),
      );
    }
    // Whisper invents text for silence; these are its own limits for that.
    final silence = segment['no_speech_prob'];
    final confidence = segment['avg_logprob'];
    if (silence is num &&
        confidence is num &&
        silence > 0.6 &&
        confidence < -1) {
      continue;
    }
    if (text.isNotEmpty && (from - endMs > pauseMs || text.length > longText)) {
      flush();
    }
    if (text.isEmpty) startMs = from;
    // Whisper's own text starts with a space where the language uses them.
    text.write(segment['text'] ?? '');
    endMs = to;
    paragraphWords.addAll(own);
  }
  flush();
  return result;
}
