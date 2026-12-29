import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/ai_client.dart';
import '../ai/stt_types.dart';
import '../ai/offline_models.dart';
import '../ai/whisper_stt.dart';
import '../ai/speech_provider.dart';

/// Lightweight JSON settings for speech providers and recording preferences.
class AppSettingsStore {
  AppSettingsStore._();

  static const _fileName = 'app_settings.json';
  static Future<void> _pendingSave = Future.value();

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

  static Future<AppSettings> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return const AppSettings();
      final map = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return AppSettings.fromJson(map);
    } catch (e) {
      debugPrint('[AppSettings] load failed: $e');
      return const AppSettings();
    }
  }

  static Future<void> save(AppSettings s, {bool strict = false}) {
    final encoded = const JsonEncoder.withIndent('  ').convert(s.toJson());
    final operation = _pendingSave.then((_) async {
      try {
        final file = await _file();
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsString(encoded, flush: true);
        await temporary.rename(file.path);
      } catch (error) {
        debugPrint('[AppSettings] save failed: $error');
        if (strict) rethrow;
      }
    });
    _pendingSave = operation.catchError((Object _) {});
    return operation;
  }
}

/// Transcript font-size preference.
enum TranscriptFontSize { small, medium, large }

class AppSettings {
  const AppSettings({
    this.speechProvider,
    this.appleSourceLanguage = '',
    this.sonioxApiKey,
    this.mossApiKey,
    this.deepSeekApiKey,
    this.claudeApiKey,
    this.aiProvider = AiProvider.claude,
    this.claudeModel = ClaudeModel.opus,
    this.openAiApiKey,
    this.geminiApiKey,
    this.openAiModel = OpenAiModel.sol,
    this.geminiModel = GeminiModel.helium,
    this.whisperHost = WhisperHost.groq,
    this.groqApiKey,
    this.offlineModel = OfflineModel.small,
    this.autoTranscribe = true,
    this.autoRealtime = true,
    this.autoActions = true,
    this.autoNames = true,
    this.transcriptLanguage = 'auto',
    this.sttMode = SttDisplayMode.transcription,
    this.translationTargetLanguage = 'zh',
    this.ownerLanguage = 'zh',
    this.guestLanguage = 'en',
    this.fontSize = TranscriptFontSize.small,
    this.themeMode = ThemeMode.system,
  });

  final String? sonioxApiKey;
  final String? mossApiKey;
  final String? deepSeekApiKey;
  final String? claudeApiKey;
  final AiProvider aiProvider;
  final ClaudeModel claudeModel;
  final String? openAiApiKey;
  final String? geminiApiKey;
  final OpenAiModel openAiModel;
  final GeminiModel geminiModel;
  final WhisperHost whisperHost;
  final String? groqApiKey;
  final OfflineModel offlineModel;

  /// Null means an existing install has not selected a provider yet.
  final SttProvider? speechProvider;
  final String appleSourceLanguage;
  final bool autoTranscribe;
  final bool autoRealtime;
  final bool autoActions;
  final bool autoNames;
  final String transcriptLanguage;
  final SttDisplayMode sttMode;
  final String translationTargetLanguage;
  final String ownerLanguage;
  final String guestLanguage;
  final TranscriptFontSize fontSize;
  final ThemeMode themeMode;

  AppSettings copyWith({
    SttProvider? speechProvider,
    String? appleSourceLanguage,
    String? sonioxApiKey,
    String? mossApiKey,
    String? deepSeekApiKey,
    String? claudeApiKey,
    AiProvider? aiProvider,
    ClaudeModel? claudeModel,
    bool? autoTranscribe,
    bool? autoRealtime,
    bool? autoActions,
    bool? autoNames,
    String? transcriptLanguage,
    SttDisplayMode? sttMode,
    String? translationTargetLanguage,
    String? ownerLanguage,
    String? guestLanguage,
    TranscriptFontSize? fontSize,
    ThemeMode? themeMode,
    bool clearSoniox = false,
    bool clearMoss = false,
    bool clearDeepSeek = false,
    bool clearClaude = false,
  }) {
    return AppSettings(
      speechProvider: speechProvider ?? this.speechProvider,
      appleSourceLanguage: appleSourceLanguage ?? this.appleSourceLanguage,
      mossApiKey: clearMoss ? null : (mossApiKey ?? this.mossApiKey),
      sonioxApiKey: clearSoniox ? null : (sonioxApiKey ?? this.sonioxApiKey),
      deepSeekApiKey: clearDeepSeek
          ? null
          : (deepSeekApiKey ?? this.deepSeekApiKey),
      claudeApiKey: clearClaude ? null : (claudeApiKey ?? this.claudeApiKey),
      aiProvider: aiProvider ?? this.aiProvider,
      claudeModel: claudeModel ?? this.claudeModel,
      openAiApiKey: openAiApiKey,
      geminiApiKey: geminiApiKey,
      openAiModel: openAiModel,
      geminiModel: geminiModel,
      whisperHost: whisperHost,
      groqApiKey: groqApiKey,
      offlineModel: offlineModel,
      autoTranscribe: autoTranscribe ?? this.autoTranscribe,
      autoRealtime: autoRealtime ?? this.autoRealtime,
      autoActions: autoActions ?? this.autoActions,
      autoNames: autoNames ?? this.autoNames,
      transcriptLanguage: transcriptLanguage ?? this.transcriptLanguage,
      sttMode: sttMode ?? this.sttMode,
      translationTargetLanguage:
          translationTargetLanguage ?? this.translationTargetLanguage,
      ownerLanguage: ownerLanguage ?? this.ownerLanguage,
      guestLanguage: guestLanguage ?? this.guestLanguage,
      fontSize: fontSize ?? this.fontSize,
      themeMode: themeMode ?? this.themeMode,
    );
  }

  Map<String, dynamic> toJson() => {
    if (speechProvider != null) 'speechProvider': speechProvider!.name,
    'appleSourceLanguage': appleSourceLanguage,
    if (sonioxApiKey != null && sonioxApiKey!.isNotEmpty)
      'sonioxApiKey': sonioxApiKey,
    if (mossApiKey != null && mossApiKey!.isNotEmpty) 'mossApiKey': mossApiKey,
    if (deepSeekApiKey != null && deepSeekApiKey!.isNotEmpty)
      'deepSeekApiKey': deepSeekApiKey,
    if (claudeApiKey != null && claudeApiKey!.isNotEmpty)
      'claudeApiKey': claudeApiKey,
    'aiProvider': aiProvider.name,
    'claudeModel': claudeModel.id,
    if (openAiApiKey != null && openAiApiKey!.isNotEmpty)
      'openAiApiKey': openAiApiKey,
    if (geminiApiKey != null && geminiApiKey!.isNotEmpty)
      'geminiApiKey': geminiApiKey,
    'openAiModel': openAiModel.id,
    'geminiModel': geminiModel.id,
    'whisperHost': whisperHost.name,
    'offlineModel': offlineModel.id,
    if (groqApiKey != null && groqApiKey!.isNotEmpty) 'groqApiKey': groqApiKey,
    'autoTranscribe': autoTranscribe,
    'autoRealtime': autoRealtime,
    'autoActions': autoActions,
    'autoNames': autoNames,
    'transcriptLanguage': transcriptLanguage,
    'sttMode': sttMode.name,
    'translationTargetLanguage': translationTargetLanguage,
    'ownerLanguage': ownerLanguage,
    'guestLanguage': guestLanguage,
    'fontSize': fontSize.name,
    'themeMode': themeMode.name,
  };

  factory AppSettings.fromJson(Map<String, dynamic> map) {
    final modeName = _str(map['sttMode']);
    final sttMode = SttDisplayMode.values.firstWhere(
      (mode) => mode.name == modeName,
      orElse: () => map['communicationModeEnabled'] == true
          ? SttDisplayMode.conversation
          : SttDisplayMode.transcription,
    );
    var ownerLanguage = (_str(map['ownerLanguage']) ?? 'zh').toLowerCase();
    var guestLanguage = (_str(map['guestLanguage']) ?? 'en').toLowerCase();
    if (ownerLanguage == guestLanguage) {
      ownerLanguage = 'zh';
      guestLanguage = 'en';
    }
    return AppSettings(
      speechProvider: SttProvider.parse(map['speechProvider']),
      appleSourceLanguage: _str(map['appleSourceLanguage']) ?? '',
      sonioxApiKey: _str(map['sonioxApiKey']),
      mossApiKey: _str(map['mossApiKey']),
      deepSeekApiKey: _str(map['deepSeekApiKey']),
      claudeApiKey: _str(map['claudeApiKey']),
      // Installs from before the choice existed keep using their DeepSeek key.
      aiProvider:
          AiProvider.parse(map['aiProvider']) ??
          (_str(map['deepSeekApiKey']) != null
              ? AiProvider.deepSeek
              : AiProvider.claude),
      claudeModel: ClaudeModel.parse(map['claudeModel']),
      openAiApiKey: _str(map['openAiApiKey']),
      geminiApiKey: _str(map['geminiApiKey']),
      openAiModel: OpenAiModel.parse(map['openAiModel']),
      geminiModel: GeminiModel.parse(map['geminiModel']),
      whisperHost: WhisperHost.parse(map['whisperHost']),
      groqApiKey: _str(map['groqApiKey']),
      offlineModel: OfflineModel.parse(map['offlineModel']),
      autoTranscribe: map['autoTranscribe'] != false,
      autoRealtime: map['autoRealtime'] != false,
      autoActions: map['autoActions'] != false,
      autoNames: map['autoNames'] != false,
      transcriptLanguage: _str(map['transcriptLanguage']) ?? 'auto',
      sttMode: sttMode,
      translationTargetLanguage: _str(map['translationTargetLanguage']) ?? 'zh',
      ownerLanguage: ownerLanguage,
      guestLanguage: guestLanguage,
      fontSize: _fontSize(map['fontSize']),
      themeMode: _themeMode(map['themeMode']),
    );
  }

  static TranscriptFontSize _fontSize(dynamic v) =>
      TranscriptFontSize.values.firstWhere(
        (size) => size.name == '$v',
        orElse: () => TranscriptFontSize.small,
      );

  static ThemeMode _themeMode(dynamic v) => ThemeMode.values.firstWhere(
    (mode) => mode.name == '$v',
    orElse: () => ThemeMode.system,
  );

  static String? _str(dynamic v) {
    final s = '$v'.trim();
    if (s.isEmpty || s == 'null') return null;
    return s;
  }
}
