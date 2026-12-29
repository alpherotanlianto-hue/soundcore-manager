import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/speech_provider.dart';
import 'package:anker_recorder/ai/stt_types.dart';
import 'package:anker_recorder/ai/whisper_stt.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('AI choice round-trips; older DeepSeek installs keep DeepSeek', () {
    expect(AppSettings.fromJson(const {}).aiProvider, AiProvider.claude);
    expect(
      AppSettings.fromJson(const {'deepSeekApiKey': 'd'}).aiProvider,
      AiProvider.deepSeek,
    );
    final restored = AppSettings.fromJson(
      const AppSettings(
        deepSeekApiKey: 'd',
        claudeApiKey: 'c',
        claudeModel: ClaudeModel.sonnet,
      ).toJson(),
    );
    expect(restored.aiProvider, AiProvider.claude);
    expect(restored.claudeApiKey, 'c');
    expect(restored.claudeModel, ClaudeModel.sonnet);
  });

  test('OpenAI, Gemini and Whisper choices round-trip', () {
    final restored = AppSettings.fromJson(
      const AppSettings(
        speechProvider: SttProvider.whisper,
        aiProvider: AiProvider.gemini,
        openAiApiKey: 'o',
        geminiApiKey: 'g',
        groqApiKey: 'q',
        openAiModel: OpenAiModel.terra,
        geminiModel: GeminiModel.carbon,
        whisperHost: WhisperHost.openAi,
      ).copyWith(autoNames: false).toJson(),
    );
    expect(restored.speechProvider, SttProvider.whisper);
    expect(restored.aiProvider, AiProvider.gemini);
    expect(restored.openAiApiKey, 'o');
    expect(restored.geminiApiKey, 'g');
    expect(restored.groqApiKey, 'q');
    expect(restored.openAiModel, OpenAiModel.terra);
    expect(restored.geminiModel, GeminiModel.carbon);
    expect(restored.whisperHost, WhisperHost.openAi);
    // A model that is no longer offered falls back to the recommended one.
    expect(
      AppSettings.fromJson(const {'openAiModel': 'gone'}).openAiModel,
      OpenAiModel.sol,
    );
  });

  test('MOSS credentials round-trip independently of Soniox', () {
    final settings = AppSettings.fromJson({
      'speechProvider': 'moss',
      'mossApiKey': 'moss-key',
      'sonioxApiKey': 'soniox-key',
    });
    expect(settings.speechProvider?.name, 'moss');
    expect(settings.toJson()['mossApiKey'], 'moss-key');
    final cleared = settings.copyWith(clearMoss: true);
    expect(cleared.mossApiKey, isNull);
    expect(cleared.sonioxApiKey, 'soniox-key');
    expect(AppSettings.fromJson({}).mossApiKey, isNull);
  });

  test('translation settings use backward-compatible defaults', () {
    final settings = AppSettings.fromJson(const {});

    expect(settings.sttMode, SttDisplayMode.transcription);
    expect(settings.translationTargetLanguage, 'zh');
    expect(settings.ownerLanguage, 'zh');
    expect(settings.guestLanguage, 'en');
    expect(settings.transcriptLanguage, 'auto');
  });

  test('translation settings round-trip through JSON', () {
    const original = AppSettings(
      sttMode: SttDisplayMode.translation,
      translationTargetLanguage: 'ja',
      ownerLanguage: 'ja',
      guestLanguage: 'ko',
    );

    final restored = AppSettings.fromJson(original.toJson());

    expect(restored.sttMode, SttDisplayMode.translation);
    expect(restored.translationTargetLanguage, 'ja');
    expect(restored.ownerLanguage, 'ja');
    expect(restored.guestLanguage, 'ko');
  });

  test('legacy communication switch migrates to conversation mode', () {
    final settings = AppSettings.fromJson(const {
      'communicationModeEnabled': true,
    });

    expect(settings.sttMode, SttDisplayMode.conversation);
  });

  test('explicit display mode takes precedence over legacy switch', () {
    final settings = AppSettings.fromJson(const {
      'sttMode': 'translation',
      'communicationModeEnabled': true,
    });

    expect(settings.sttMode, SttDisplayMode.translation);
  });

  test('duplicate persisted languages fall back to a valid pair', () {
    final settings = AppSettings.fromJson(const {
      'sttMode': 'conversation',
      'ownerLanguage': 'en',
      'guestLanguage': 'en',
    });

    expect(settings.ownerLanguage, 'zh');
    expect(settings.guestLanguage, 'en');
  });

  test('legacy xAI settings are ignored when settings are rewritten', () {
    final settings = AppSettings.fromJson(const {
      'sttProvider': 'xai',
      'xaiApiKey': 'obsolete',
    });

    expect(settings.toJson(), isNot(contains('sttProvider')));
    expect(settings.toJson(), isNot(contains('xaiApiKey')));
  });
}
