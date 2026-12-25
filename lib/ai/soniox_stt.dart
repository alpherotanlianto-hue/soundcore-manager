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

/// Soniox async (file) STT — upload → create job → poll → transcript.
///
/// Docs: `https://api.soniox.com/v1/files` + `/v1/transcriptions`
class SonioxSttService {
  SonioxSttService({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  /// Override or set from env `SONIOX_API_KEY`.
  String? apiKeyOverride;

  static const _base = 'https://api.soniox.com/v1';
  static const _model = 'stt-async-v5';
  /// Long enough for a slow mobile connection (about 40 KB/s).
  static Duration _uploadTimeout(int bytes) =>
      Duration(seconds: 120 + bytes ~/ 40000);
  static const _createTimeout = Duration(seconds: 60);
  static const _statusTimeout = Duration(seconds: 30);
  static const _transcriptTimeout = Duration(seconds: 60);
  static const _deleteTimeout = Duration(seconds: 15);

  String? get apiKey {
    final o = apiKeyOverride?.trim();
    if (o != null && o.isNotEmpty) return o;
    final env = Platform.environment['SONIOX_API_KEY']?.trim();
    if (env != null && env.isNotEmpty) return env;
    return null;
  }

  bool get isConfigured => apiKey != null;

  Map<String, String> get _authHeaders => {
    'Authorization': 'Bearer ${apiKey!}',
  };

  /// Transcribe a local raw Opus / Ogg path.
  Future<SttResult> transcribePath(
    String path, {
    String? language,
    SttFileProgressCallback? onProgress,
  }) async {
    final key = apiKey;
    if (key == null) {
      throw StateError('Soniox API key is not set. Add one in Settings.');
    }

    onProgress?.call(const SttFileProgress(SttFileStage.preparing));
    final playable = await OggOpus.ensurePlayable(path);
    final file = File(playable);
    if (!await file.exists() || await file.length() < 64) {
      throw StateError('Audio is too short or invalid to transcribe.');
    }

    final upload = await compressForUpload(playable);
    final Uint8List bytes;
    try {
      bytes = await File(upload.path).readAsBytes();
    } finally {
      await upload.dispose();
    }
    final name = upload.path.split('/').last;
    final filename = name.endsWith('.ogg') || OggOpus.isWav(bytes)
        ? name
        : '$name.ogg';

    String? fileId;
    String? transcriptionId;
    try {
      fileId = await _uploadFile(bytes, filename, onProgress: onProgress);
      onProgress?.call(const SttFileProgress(SttFileStage.queued));
      transcriptionId = await _createTranscription(
        fileId: fileId,
        language: language,
      );
      await _waitCompleted(transcriptionId, onProgress: onProgress);
      onProgress?.call(const SttFileProgress(SttFileStage.fetching));
      final (text, segments) = await _fetchTranscript(transcriptionId);
      return SttResult(
        text: normalizeSttText(text),
        sourcePath: path,
        language: language,
        segments: segments,
      );
    } finally {
      // Best-effort cleanup (Soniox quotas file storage).
      if (transcriptionId != null) {
        unawaited(_delete('$_base/transcriptions/$transcriptionId'));
      }
      if (fileId != null) {
        unawaited(_delete('$_base/files/$fileId'));
      }
    }
  }

  Future<String> _uploadFile(
    Uint8List bytes,
    String filename, {
    SttFileProgressCallback? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', Uri.parse('$_base/files'));
    req.headers.addAll(_authHeaders);
    req.files.add(
      multipartFileWithProgress(
        field: 'file',
        bytes: bytes,
        filename: filename,
        onProgress: (sent, total) => onProgress?.call(
          SttFileProgress(
            SttFileStage.uploading,
            uploadedBytes: sent,
            totalBytes: total,
          ),
        ),
      ),
    );
    debugPrint('[Soniox] upload $filename ${bytes.length}B');
    final streamed = await _client
        .send(req)
        .timeout(_uploadTimeout(bytes.length));
    final body = await streamed.stream.bytesToString();
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      throw StateError(
        _httpError('upload', streamed.statusCode, body),
      );
    }
    final json = jsonDecode(body) as Map<String, dynamic>;
    final id = '${json['id'] ?? ''}';
    if (id.isEmpty) throw StateError('Soniox upload missing id: $body');
    return id;
  }

  Future<String> _createTranscription({
    required String fileId,
    String? language,
  }) async {
    final config = <String, dynamic>{
      'model': _model,
      'file_id': fileId,
      'enable_language_identification': true,
      'enable_speaker_diarization': true,
    };
    if (language != null && language.isNotEmpty && language != 'auto') {
      config['language_hints'] = [language];
    }

    debugPrint('[Soniox] create transcription file_id=$fileId');
    final res = await _client
        .post(
          Uri.parse('$_base/transcriptions'),
          headers: {..._authHeaders, 'Content-Type': 'application/json'},
          body: jsonEncode(config),
        )
        .timeout(_createTimeout);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError(
        _httpError('create', res.statusCode, res.body),
      );
    }
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    final id = '${json['id'] ?? ''}';
    if (id.isEmpty) throw StateError('Soniox create missing id: ${res.body}');
    return id;
  }

  Future<void> _waitCompleted(
    String transcriptionId, {
    Duration timeout = const Duration(minutes: 3),
    SttFileProgressCallback? onProgress,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final res = await _client
          .get(
            Uri.parse('$_base/transcriptions/$transcriptionId'),
            headers: _authHeaders,
          )
          .timeout(_statusTimeout);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw StateError(
          _httpError('status', res.statusCode, res.body),
        );
      }
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      final status = '${json['status'] ?? ''}';
      if (status == 'completed') return;
      if (status == 'error') {
        throw StateError(
          'Soniox transcription error: ${json['error_message'] ?? res.body}',
        );
      }
      onProgress?.call(
        SttFileProgress(
          status == 'queued' ? SttFileStage.queued : SttFileStage.processing,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    throw TimeoutException('Soniox transcription timeout');
  }

  Future<(String, List<TranscriptSegment>)> _fetchTranscript(
    String transcriptionId,
  ) async {
    final res = await _client
        .get(
          Uri.parse('$_base/transcriptions/$transcriptionId/transcript'),
          headers: _authHeaders,
        )
        .timeout(_transcriptTimeout);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw StateError(
        _httpError('transcript', res.statusCode, res.body),
      );
    }
    final json = jsonDecode(res.body) as Map<String, dynamic>;
    final tokens = json['tokens'];
    if (tokens is List) {
      final segments = buildTranscriptSegments(tokens);
      final rendered = renderSonioxTokens(tokens);
      if (segments.isNotEmpty || rendered.isNotEmpty) {
        return (rendered.isNotEmpty ? rendered : '${json['text'] ?? ''}'.trim(), segments);
      }
    }
    return ('${json['text'] ?? ''}'.trim(), <TranscriptSegment>[]);
  }

  /// Map a non-2xx Soniox response to app-appropriate wording.
  static String _httpError(String operation, int statusCode, String body) {
    switch (statusCode) {
      case 401:
        return 'Soniox API key is invalid — check it in Settings';
      case 402:
        return 'Soniox balance is empty — top up at soniox.com';
      default:
        return 'Soniox $operation HTTP $statusCode: $body';
    }
  }

  Future<void> _delete(String url) async {
    try {
      await _client
          .delete(Uri.parse(url), headers: _authHeaders)
          .timeout(_deleteTimeout);
    } catch (e) {
      debugPrint('[Soniox] cleanup $url: $e');
    }
  }

  void dispose() {
    _client.close();
  }
}
