import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../ai/chat_service.dart';
import '../ai/summary_service.dart';
import '../ai/transcript_segment.dart';
import 'recording.dart';

typedef TranscriptStoreData = ({
  Map<String, String> byPath,
  Map<int, String> byFileId,
  Map<String, Map<String, String>> aliasesByPath,
  Map<int, Map<String, String>> aliasesByFileId,
  Map<String, TranscriptMetadata> metadata,
  Map<String, RecordingTranslation> translations,
  Map<String, RecordingSummary> summaries,
  Map<String, List<TranscriptSegment>> segmentsByPath,
  Map<String, String> rawByPath,
  Map<String, List<ChatMessage>> chats,
  Map<String, String> chatTranscripts,
});

/// Persists completed per-recording transcripts on the app device.
class TranscriptStore {
  TranscriptStore._();

  static const _fileName = 'transcripts.json';
  static Future<void> _pendingSave = Future<void>.value();

  static Future<File> _file() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return File(p.join(dir.path, _fileName));
  }

  static TranscriptStoreData _emptyData() => (
    byPath: <String, String>{},
    byFileId: <int, String>{},
    aliasesByPath: <String, Map<String, String>>{},
    aliasesByFileId: <int, Map<String, String>>{},
    metadata: <String, TranscriptMetadata>{},
    translations: <String, RecordingTranslation>{},
    summaries: <String, RecordingSummary>{},
    segmentsByPath: <String, List<TranscriptSegment>>{},
    rawByPath: <String, String>{},
    chats: <String, List<ChatMessage>>{},
    chatTranscripts: <String, String>{},
  );

  static Future<TranscriptStoreData> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return _emptyData();
      final json = jsonDecode(await file.readAsString());
      return decode(json);
    } catch (e) {
      debugPrint('[TranscriptStore] load failed: $e');
      return _emptyData();
    }
  }

  @visibleForTesting
  static TranscriptStoreData decode(Object? json) {
    if (json is! Map) return _emptyData();

    final byPath = <String, String>{};
    final paths = json['byPath'];
    if (paths is Map) {
      for (final entry in paths.entries) {
        final text = entry.value;
        if (text is String && text.isNotEmpty) {
          byPath['${entry.key}'] = text;
        }
      }
    }

    final byFileId = <int, String>{};
    final ids = json['byFileId'];
    if (ids is Map) {
      for (final entry in ids.entries) {
        final id = int.tryParse('${entry.key}');
        final text = entry.value;
        if (id != null && text is String && text.isNotEmpty) {
          byFileId[id] = text;
        }
      }
    }

    final aliasesByPath = _decodeAliases<String>(
      json['aliasesByPath'],
      (key) => '$key',
    );
    final aliasesByFileId = _decodeAliases<int>(
      json['aliasesByFileId'],
      (key) => int.tryParse('$key'),
    );
    return (
      byPath: byPath,
      byFileId: byFileId,
      aliasesByPath: aliasesByPath,
      aliasesByFileId: aliasesByFileId,
      metadata: _decodeMetadata(json['metadata']),
      translations: _decodeTranslations(json['translations']),
      summaries: _decodeSummaries(json['summaries']),
      segmentsByPath: _decodeSegments(json['segmentsByPath']),
      rawByPath: _decodeRaw(json['rawByPath']),
      chats: _decodeChats(json['chats']),
      chatTranscripts: _decodeRaw(json['chatTranscripts']),
    );
  }

  static Map<String, List<ChatMessage>> _decodeChats(Object? value) {
    final output = <String, List<ChatMessage>>{};
    if (value is! Map) return output;
    for (final entry in value.entries) {
      if (entry.value is! List) continue;
      try {
        final messages = [
          for (final m in entry.value as List)
            ChatMessage.fromJson(Map<String, dynamic>.from(m as Map)),
        ];
        if (messages.isNotEmpty) output['${entry.key}'] = messages;
      } catch (_) {
        // Skip a corrupt chat; the recording itself is unaffected.
      }
    }
    return output;
  }

  static Map<String, List<TranscriptSegment>> _decodeSegments(Object? value) {
    final output = <String, List<TranscriptSegment>>{};
    if (value is! Map) return output;
    for (final entry in value.entries) {
      final segments = decodeTranscriptSegments(entry.value);
      if (entry.key is String && segments.isNotEmpty) {
        output[entry.key as String] = segments;
      }
    }
    return output;
  }

  static Map<String, String> _decodeRaw(Object? value) {
    final output = <String, String>{};
    if (value is! Map) return output;
    for (final entry in value.entries) {
      if (entry.key is String && entry.value is String) {
        final text = (entry.value as String).trim();
        if (text.isNotEmpty) output[entry.key as String] = text;
      }
    }
    return output;
  }

  static Map<String, TranscriptMetadata> _decodeMetadata(Object? value) {
    if (value is! Map) return {};
    return {
      for (final entry in value.entries)
        if (entry.key is String && entry.value is Map)
          entry.key as String: TranscriptMetadata.fromJson(entry.value as Map),
    };
  }

  static Map<String, RecordingTranslation> _decodeTranslations(Object? value) {
    final output = <String, RecordingTranslation>{};
    if (value is Map) {
      for (final entry in value.entries) {
        final translation = RecordingTranslation.decode(entry.value);
        if (entry.key is String && translation != null) {
          output[entry.key as String] = translation;
        }
      }
    }
    return output;
  }

  static Map<String, RecordingSummary> _decodeSummaries(Object? value) {
    final output = <String, RecordingSummary>{};
    if (value is Map) {
      for (final entry in value.entries) {
        if (entry.key is String && entry.value is Map) {
          try {
            output[entry.key as String] = RecordingSummary.fromJson(
              Map<String, dynamic>.from(entry.value as Map),
            );
          } catch (_) {
            // Skip corrupt summary entries; the transcript is unaffected.
          }
        }
      }
    }
    return output;
  }

  static Map<K, Map<String, String>> _decodeAliases<K>(
    Object? json,
    K? Function(Object? key) parseKey,
  ) {
    final decoded = <K, Map<String, String>>{};
    if (json is! Map) return decoded;
    for (final entry in json.entries) {
      final key = parseKey(entry.key);
      final rawAliases = entry.value;
      if (key == null || rawAliases is! Map) continue;
      final aliases = <String, String>{};
      for (final aliasEntry in rawAliases.entries) {
        final id = '${aliasEntry.key}'.trim();
        final alias = aliasEntry.value;
        if (id.isNotEmpty && alias is String && alias.trim().isNotEmpty) {
          aliases[id] = alias.trim();
        }
      }
      if (aliases.isNotEmpty) decoded[key] = aliases;
    }
    return decoded;
  }

  static Future<void> save({
    required Map<String, String> byPath,
    required Map<int, String> byFileId,
    required Map<String, Map<String, String>> aliasesByPath,
    required Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata = const {},
    Map<String, RecordingTranslation> translations = const {},
    Map<String, RecordingSummary> summaries = const {},
    Map<String, List<TranscriptSegment>> segmentsByPath = const {},
    Map<String, String> rawByPath = const {},
    Map<String, List<ChatMessage>> chats = const {},
    Map<String, String> chatTranscripts = const {},
    bool strict = false,
  }) {
    final paths = Map<String, String>.from(byPath);
    final ids = Map<int, String>.from(byFileId);
    final pathAliases = _copyAliases(aliasesByPath);
    final idAliases = _copyAliases(aliasesByFileId);
    final meta = Map<String, TranscriptMetadata>.from(metadata);
    final translated = Map<String, RecordingTranslation>.from(translations);
    final sums = Map<String, RecordingSummary>.from(summaries);
    final segs = segmentsByPath.map(
      (key, value) => MapEntry(key, List<TranscriptSegment>.from(value)),
    );
    final raws = Map<String, String>.from(rawByPath);
    final chatCopies = Map<String, List<ChatMessage>>.from(chats);
    final chatTexts = Map<String, String>.from(chatTranscripts);
    final operation = _pendingSave.then(
      (_) => _write(
        paths,
        ids,
        pathAliases,
        idAliases,
        meta,
        translated,
        sums,
        segs,
        raws,
        chatCopies,
        chatTexts,
        strict,
      ),
    );
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }

  static Map<K, Map<String, String>> _copyAliases<K>(
    Map<K, Map<String, String>> source,
  ) => source.map(
    (key, aliases) => MapEntry(key, Map<String, String>.from(aliases)),
  );

  @visibleForTesting
  static Map<String, dynamic> encode({
    required Map<String, String> byPath,
    required Map<int, String> byFileId,
    required Map<String, Map<String, String>> aliasesByPath,
    required Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata = const {},
    Map<String, RecordingTranslation> translations = const {},
    Map<String, RecordingSummary> summaries = const {},
    Map<String, List<TranscriptSegment>> segmentsByPath = const {},
    Map<String, String> rawByPath = const {},
    Map<String, List<ChatMessage>> chats = const {},
    Map<String, String> chatTranscripts = const {},
  }) => <String, dynamic>{
    'version': 3,
    'byPath': byPath,
    'byFileId': byFileId.map((id, text) => MapEntry('$id', text)),
    'aliasesByPath': aliasesByPath,
    'aliasesByFileId': aliasesByFileId.map(
      (id, aliases) => MapEntry('$id', aliases),
    ),
    'metadata': metadata.map((key, value) => MapEntry(key, value.toJson())),
    'translations': translations.map(
      (key, value) => MapEntry(key, value.toJson()),
    ),
    'summaries': summaries.map((key, value) => MapEntry(key, value.toJson())),
    'segmentsByPath': segmentsByPath.map(
      (key, value) => MapEntry(
        key,
        [for (final s in value) s.toJson()],
      ),
    ),
    'rawByPath': rawByPath,
    'chats': chats.map(
      (key, value) => MapEntry(key, [for (final m in value) m.toJson()]),
    ),
    'chatTranscripts': chatTranscripts,
  };

  static Future<void> _write(
    Map<String, String> byPath,
    Map<int, String> byFileId,
    Map<String, Map<String, String>> aliasesByPath,
    Map<int, Map<String, String>> aliasesByFileId,
    Map<String, TranscriptMetadata> metadata,
    Map<String, RecordingTranslation> translations,
    Map<String, RecordingSummary> summaries,
    Map<String, List<TranscriptSegment>> segmentsByPath,
    Map<String, String> rawByPath,
    Map<String, List<ChatMessage>> chats,
    Map<String, String> chatTranscripts,
    bool strict,
  ) async {
    try {
      final file = await _file();
      final json = encode(
        byPath: byPath,
        byFileId: byFileId,
        aliasesByPath: aliasesByPath,
        aliasesByFileId: aliasesByFileId,
        metadata: metadata,
        translations: translations,
        summaries: summaries,
        segmentsByPath: segmentsByPath,
        rawByPath: rawByPath,
        chats: chats,
        chatTranscripts: chatTranscripts,
      );
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(
        const JsonEncoder.withIndent('  ').convert(json),
        flush: true,
      );
      await temporary.rename(file.path);
    } catch (e) {
      debugPrint('[TranscriptStore] save failed: $e');
      if (strict) rethrow;
    }
  }
}
