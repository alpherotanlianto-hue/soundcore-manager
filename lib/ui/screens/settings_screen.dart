import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/ai_client.dart';
import '../../ai/stt_types.dart';
import '../../ai/moss_stt.dart';
import '../../ai/apple_speech.dart';
import '../../ai/soniox_languages.dart';
import '../../ai/offline_models.dart';
import '../../ai/whisper_stt.dart';
import '../../state/app_settings_store.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/service_logo.dart';
import '../widgets/widgets.dart';

/// Processing choices apply to the next recording.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();

    return PageScaffold(
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            20,
            16,
            20,
            PageScaffold.bottomInset(context),
          ),
          children: [
            const PageTitle('Settings'),
            const SizedBox(height: 24),
            const SectionLabel('Transfer'),
            _SettingsGroup(
              key: const ValueKey('settings-transfer-group'),
              child: _SettingsSwitch(
                title: 'Auto transfer',
                subtitle: c.autoTransferActive
                    ? 'Transferring unexported recordings from the device…'
                    : 'Automatically download recordings from the device',
                value: c.autoRealtime,
                onChanged: c.setAutoRealtime,
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Speech & Translation'),
            _SettingsGroup(
              key: const ValueKey('settings-stt-group'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _SettingsSwitch(
                    title: 'Auto transcribe',
                    subtitle: !c.speechProvider.isLive
                        ? 'Generate text after recording ends'
                        : 'Generate text while recording',
                    value: c.autoTranscribe,
                    onChanged: c.setAutoTranscribe,
                  ),
                  const Divider(height: 32),
                  _ProviderSelector(controller: c),
                  const SizedBox(height: 16),
                  if (c.speechProvider == SttProvider.soniox) ...[
                    _ApiKeyField(
                      key: const ValueKey('apikey-soniox'),
                      label: 'Soniox API Key',
                      initialValue: c.sonioxApiKeyStored ?? '',
                      onSave: c.setSonioxApiKey,
                      keyUrl: 'https://console.soniox.com',
                      privacyNote: 'Audio is sent to Soniox for transcription',
                    ),
                    const SizedBox(height: 14),
                    _TranscriptLanguageSelector(controller: c),
                  ] else if (c.speechProvider == SttProvider.moss)
                    _MossKeyField(controller: c)
                  else if (c.speechProvider == SttProvider.whisper)
                    _WhisperSettings(controller: c)
                  else if (c.speechProvider == SttProvider.offline)
                    _OfflineSettings(controller: c)
                  else
                    _AppleLanguageSettings(controller: c),
                  if (c.isLiveSession) ...[
                    const SizedBox(height: 12),
                    Text(
                      'Changes apply to the next recording',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),
                  ],
                  if (c.speechProvider.isLive) ...[
                    const Divider(height: 36),
                    _SttModeSelector(controller: c),
                  ],
                  if (c.mossRecoveryError != null) Text(c.mossRecoveryError!),
                  if (c.sttMode == SttDisplayMode.translation &&
                      c.speechProvider == SttProvider.soniox) ...[
                    const SizedBox(height: 14),
                    _TranslationLanguageSettings(controller: c),
                  ],
                  if (c.speechProvider == SttProvider.soniox &&
                      c.sttMode == SttDisplayMode.conversation) ...[
                    const SizedBox(height: 14),
                    _CommunicationLanguageSettings(controller: c),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('AI Summary, To-dos & Chat'),
            _SettingsGroup(
              key: const ValueKey('settings-summary-group'),
              child: _AiSettings(controller: c),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Display'),
            _SettingsGroup(
              key: const ValueKey('settings-display-group'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _ThemeSelector(controller: c),
                  const SizedBox(height: 22),
                  _FontSizeSelector(controller: c),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AiSettings extends StatelessWidget {
  const _AiSettings({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final config = controller.aiConfig;
    final names = controller.recordingNames;
    final unnamed = controller.unnamedRecordings.length;
    final model = config.model;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ServiceChooser<AiProvider>(
          key: const ValueKey('ai-provider'),
          label: 'AI service',
          values: AiProvider.values,
          selected: config.provider,
          logo: ServiceLogo.ai,
          name: (provider) => provider.label,
          onSelected: (provider) =>
              controller.setAiConfig(config.withProvider(provider)),
        ),
        const SizedBox(height: 18),
        if (model != null) ...[
          DropdownButtonFormField<AiModel>(
            key: ValueKey('ai-model-${model.id}'),
            initialValue: model,
            decoration: const InputDecoration(labelText: 'Model'),
            isExpanded: true,
            items: [
              for (final option in config.models)
                DropdownMenuItem(
                  value: option,
                  child: Text(option.label, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) {
              if (value != null) {
                controller.setAiConfig(config.withModel(value));
              }
            },
          ),
          const SizedBox(height: 14),
        ],
        _ApiKeyField(
          key: ValueKey('apikey-${config.provider.name.toLowerCase()}'),
          label: '${config.provider.label} API Key',
          initialValue: config.apiKey ?? '',
          // Read the settings again: they may have changed since this build.
          onSave: (key) => controller.setAiConfig(
            controller.aiConfig.withKey(config.provider, key),
          ),
          keyUrl: config.provider.keyUrl,
          privacyNote: switch (config.provider) {
            AiProvider.claude =>
              'Transcripts and chat questions are sent to Anthropic. Usage '
                  'is billed to your Claude Console account, separate from a '
                  'Claude subscription.',
            AiProvider.openAi =>
              'Transcripts and chat questions are sent to OpenAI. Usage is '
                  'billed to your OpenAI API account, separate from a ChatGPT '
                  'subscription.',
            AiProvider.gemini =>
              'Transcripts and chat questions are sent to Google. On the '
                  'free tier Google may use them to improve its products.',
            AiProvider.deepSeek =>
              'Transcripts and chat questions are sent to DeepSeek.',
          },
        ),
        const Divider(height: 36),
        _SettingsSwitch(
          title: 'Find to-dos automatically',
          subtitle:
              'Sends each new transcript to ${config.provider.label} and '
              'lists tasks and appointments in the To-do tab',
          value: controller.autoActions,
          onChanged: controller.setAutoActions,
        ),
        const Divider(height: 36),
        _SettingsSwitch(
          title: 'Name recordings automatically',
          subtitle:
              'Uses the calendar event at that time. Without one, '
              '${config.provider.label} finds a short name from the '
              'transcript. Names you type are never changed',
          value: controller.autoNames,
          onChanged: controller.setAutoNames,
        ),
        if (controller.autoNames &&
            (unnamed > 0 || names.left > 0 || names.error != null)) ...[
          if (names.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                names.error!,
                style: TextStyle(color: AppColors.coral, height: 1.4),
              ),
            ),
          if (unnamed > 0 || names.left > 0)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: names.left > 0
                    ? null
                    : controller.nameOlderRecordings,
                child: Text(
                  names.left > 0
                      ? 'Naming recordings, ${names.left} left…'
                      : unnamed == 1
                      ? 'Name 1 older recording'
                      : 'Name $unnamed older recordings',
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _ThemeSelector extends StatelessWidget {
  const _ThemeSelector({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Theme',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
        ),
        const SizedBox(height: 10),
        PillSegments<ThemeMode>(
          key: const ValueKey('theme-mode-selector'),
          segments: const [
            ButtonSegment(value: ThemeMode.light, label: Text('Light')),
            ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
            ButtonSegment(value: ThemeMode.system, label: Text('System')),
          ],
          selected: {controller.themeMode},
          onSelectionChanged: (selection) {
            if (selection.isNotEmpty) controller.setThemeMode(selection.first);
          },
        ),
      ],
    );
  }
}


class _FontSizeSelector extends StatelessWidget {
  const _FontSizeSelector({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Font size',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
        ),
        const SizedBox(height: 10),
        PillSegments<TranscriptFontSize>(
          key: const ValueKey('font-size-selector'),
          segments: const [
            ButtonSegment(
              value: TranscriptFontSize.small,
              label: Text('Small'),
            ),
            ButtonSegment(
              value: TranscriptFontSize.medium,
              label: Text('Medium'),
            ),
            ButtonSegment(
              value: TranscriptFontSize.large,
              label: Text('Large'),
            ),
          ],
          selected: {c.transcriptFontSize},
          onSelectionChanged: (selection) {
            if (selection.isNotEmpty) c.setTranscriptFontSize(selection.first);
          },
        ),
      ],
    );
  }
}

class _ProviderSelector extends StatelessWidget {
  const _ProviderSelector({required this.controller});
  final RecorderController controller;
  @override
  Widget build(BuildContext context) => ServiceChooser<SttProvider>(
    key: const ValueKey('speech-provider'),
    label: 'Speech service',
    values: controller.speechProviders,
    selected: controller.speechProvider,
    logo: ServiceLogo.speech,
    name: (provider) => provider.label,
    onSelected: controller.setSpeechProvider,
  );
}

class _WhisperSettings extends StatelessWidget {
  const _WhisperSettings({required this.controller});
  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final host = controller.whisperHost;
    final openAi = host == WhisperHost.openAi;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ServiceChooser<WhisperHost>(
          key: const ValueKey('whisper-host'),
          label: 'Run Whisper on',
          values: WhisperHost.values,
          selected: host,
          logo: ServiceLogo.whisperHost,
          name: (host) => host.label,
          onSelected: controller.setWhisperHost,
        ),
        const SizedBox(height: 10),
        Text(
          openAi
              ? 'OpenAI switches Whisper off on 26 February 2027. Groq keeps '
                    'offering it.'
              : 'Groq runs the newer Whisper large v3.',
          style: TextStyle(
            color: openAi ? AppColors.coral : AppColors.textSecondary,
            fontSize: 13,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 14),
        _ApiKeyField(
          key: ValueKey('apikey-whisper-${host.name}'),
          label: '${host.label} API Key',
          initialValue:
              (openAi
                  ? controller.aiConfig.openAiApiKey
                  : controller.groqApiKey) ??
              '',
          onSave: (key) => openAi
              ? controller.setAiConfig(
                  controller.aiConfig.withKey(AiProvider.openAi, key),
                )
              : controller.setGroqApiKey(key),
          keyUrl: openAi
              ? AiProvider.openAi.keyUrl
              : 'https://console.groq.com/keys',
          privacyNote:
              'Audio is sent to ${host.label}. Whisper transcribes after the '
              'recording ends and does not tell speakers apart. Use Soniox '
              'for live text and speaker names.',
        ),
        const SizedBox(height: 14),
        _TranscriptLanguageSelector(controller: controller),
      ],
    );
  }
}

class _OfflineSettings extends StatelessWidget {
  const _OfflineSettings({required this.controller});
  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final store = controller.offlineModels!;
    final model = controller.offlineModel;
    final downloading = store.downloading == model;
    final note = TextStyle(
      color: AppColors.textSecondary,
      fontSize: 13,
      height: 1.35,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<OfflineModel>(
          key: const ValueKey('offline-model'),
          initialValue: model,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Model'),
          items: [
            for (final option in OfflineModel.values)
              DropdownMenuItem(
                value: option,
                child: Text(
                  '${option.label} (${_megabytes(option.bytes)})',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (value) {
            if (value != null) controller.setOfflineModel(value);
          },
        ),
        const SizedBox(height: 8),
        Text(model.advice, style: note),
        const SizedBox(height: 14),
        if (downloading) ...[
          LinearProgressIndicator(value: store.progress, minHeight: 4),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Downloading ${(store.progress * 100).floor()}%',
                style: note,
              ),
              TextButton(
                onPressed: store.cancel,
                child: const Text('Stop'),
              ),
            ],
          ),
        ] else if (store.isReady(model))
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('Ready on this phone', style: note),
              TextButton(
                onPressed: controller.fileProcessingBusy
                    ? null
                    : () => store.delete(model),
                child: const Text('Remove model'),
              ),
            ],
          )
        else
          FilledButton.icon(
            onPressed: store.downloading == null
                ? () => store.download(model)
                : null,
            icon: const Icon(Icons.download_rounded),
            label: Text('Download ${_megabytes(model.bytes)}'),
          ),
        if (store.error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              error,
              style: note.copyWith(color: AppColors.coral),
            ),
          ),
        const SizedBox(height: 14),
        _TranscriptLanguageSelector(controller: controller),
        const SizedBox(height: 10),
        Text(
          'Audio stays on this phone and no key is needed. Choosing the '
          'language gives better results than Auto. Text appears after the '
          'recording ends, without speaker names. Long recordings take a '
          'while and use battery.',
          style: note,
        ),
      ],
    );
  }
}

String _megabytes(int bytes) => '${(bytes / 1000000).round()} MB';

class _AppleLanguageSettings extends StatelessWidget {
  const _AppleLanguageSettings({required this.controller});
  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final capabilities = c.appleCapabilities;
    final preparing = c.appleLanguagePreparationBusy;
    final loading = c.appleCapabilitiesLoading;
    if (!capabilities.supported) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            loading
                ? 'Checking device support…'
                : c.appleSetupError ?? 'Apple On-device requires iOS 26 and a supported device.',
            style: TextStyle(color: AppColors.textSecondary, height: 1.4),
          ),
          if (!loading)
            TextButton.icon(
              onPressed: c.refreshAppleCapabilities,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Check again'),
            ),
        ],
      );
    }
    final speechReady = capabilities.speechStatus == SpeechResourceStatus.ready;
    final translationReady =
        capabilities.translationStatus == SpeechResourceStatus.ready;
    final requiresDownload =
        capabilities.speechStatus == SpeechResourceStatus.needsDownload ||
        capabilities.translationStatus == SpeechResourceStatus.needsDownload;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _AppleLanguageField(
          label: 'Source language',
          value: c.appleSourceLanguage,
          languages: capabilities.speechLanguages,
          onChanged: preparing ? null : c.setAppleSourceLanguage,
        ),
        const SizedBox(height: 16),
        _AppleLanguageField(
          label: 'Translation target language',
          value: c.translationTargetLanguage,
          languages: capabilities.translationLanguages,
          onChanged: preparing ? null : c.setTranslationTargetLanguage,
        ),
        const SizedBox(height: 12),
        Text(
          preparing
              ? 'Preparing languages…'
              : loading
              ? 'Checking languages…'
              : !speechReady
              ? (capabilities.speechStatus == SpeechResourceStatus.unsupported
                    ? 'Please choose a supported source language'
                    : 'Transcription language needs to be downloaded')
              : !translationReady
              ? (capabilities.translationStatus ==
                        SpeechResourceStatus.unsupported
                    ? 'Transcription is ready; choose a supported translation language pair'
                    : 'Transcription is ready; translation language needs to be downloaded')
              : 'Transcription and translation languages are ready',
          style: TextStyle(
            color: AppColors.textSecondary,
            fontSize: 13,
            height: 1.4,
          ),
        ),
        if (c.appleSetupError != null) ...[
          const SizedBox(height: 8),
          Text(
            c.appleSetupError!,
            style: TextStyle(
              color: AppColors.coral,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
        if (requiresDownload || preparing || c.appleSetupError != null) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              key: const ValueKey('prepare-apple-languages'),
              onPressed: preparing || loading || c.isLiveSession
                  ? null
                  : c.prepareAppleLanguages,
              icon: preparing
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_rounded),
              label: Text(
                preparing
                    ? 'Preparing…'
                    : c.appleSetupError == null
                    ? 'Download & prepare languages'
                    : 'Retry',
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _AppleLanguageField extends StatelessWidget {
  const _AppleLanguageField({
    required this.label,
    required this.value,
    required this.languages,
    required this.onChanged,
  });
  final String label;
  final String value;
  final List<SpeechLanguage> languages;
  final ValueChanged<String>? onChanged;
  @override
  Widget build(BuildContext context) {
    final selected = languages
        .where((language) => language.code.toLowerCase() == value.toLowerCase())
        .firstOrNull
        ?.code;
    return DropdownButtonFormField<String>(
      key: ValueKey('apple-language-$label-$selected'),
      initialValue: selected,
      isExpanded: true,
      decoration: InputDecoration(labelText: label),
      hint: const Text('Choose language'),
      items: [
        for (final language in languages)
          DropdownMenuItem(
            value: language.code,
            child: Text(language.name, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (value) {
              if (value != null) onChanged!(value);
            },
    );
  }
}

class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SurfaceCard(child: child);
  }
}

class _TranscriptLanguageSelector extends StatelessWidget {
  const _TranscriptLanguageSelector({required this.controller});

  static const _languages = [
    ('auto', 'Auto'),
    ('id', 'Indonesian'),
    ('ms', 'Malay'),
    ('vi', 'Vietnamese'),
    ('th', 'Thai'),
    ('tl', 'Filipino'),
    ('my', 'Burmese'),
    ('zh', 'Chinese'),
    ('en', 'English'),
    ('ja', 'Japanese'),
    ('ko', 'Korean'),
  ];

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final selected =
        _languages.any(
          (language) => language.$1 == controller.transcriptLanguage,
        )
        ? controller.transcriptLanguage
        : 'auto';
    return DropdownButtonFormField<String>(
      key: const ValueKey('transcript-language-selector'),
      initialValue: selected,
      decoration: const InputDecoration(labelText: 'Language hint'),
      isExpanded: true,
      items: [
        for (final language in _languages)
          DropdownMenuItem(value: language.$1, child: Text(language.$2)),
      ],
      onChanged: (value) {
        if (value != null) controller.setTranscriptLanguage(value);
      },
    );
  }
}

class _SttModeSelector extends StatelessWidget {
  const _SttModeSelector({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final soniox = c.speechProvider == SttProvider.soniox;
    final subtitle = !c.autoTranscribe
        ? 'Turn on auto transcription first'
        : soniox
        ? 'Translation is one-way; conversation is two-way'
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Live mode',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 3),
          Text(
            subtitle,
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
              height: 1.35,
            ),
          ),
        ],
        const SizedBox(height: 10),
        PillSegments<SttDisplayMode>(
          key: const ValueKey('stt-display-mode-selector'),
          segments: [
            const ButtonSegment(
              value: SttDisplayMode.transcription,
              label: Text('Transcribe'),
            ),
            ButtonSegment(
              value: SttDisplayMode.translation,
              label: const Text('Translate'),
              enabled:
                  c.autoTranscribe &&
                  (c.speechProvider == SttProvider.apple
                      ? c.appleTranslationAvailable
                      : c.sonioxTranslationModeAvailable),
            ),
            if (soniox)
              ButtonSegment(
                value: SttDisplayMode.conversation,
                label: const Text('Conversation'),
                enabled: c.conversationModeAvailable,
              ),
          ],
          selected: {c.sttMode},
          onSelectionChanged: (selection) {
            if (selection.isNotEmpty) c.setSttMode(selection.first);
          },
        ),
      ],
    );
  }
}

class _TranslationLanguageSettings extends StatelessWidget {
  const _TranslationLanguageSettings({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    return _LanguageField(
      label: 'Target language',
      code: controller.translationTargetLanguage,
      excludedCode: null,
      onSelected: controller.setTranslationTargetLanguage,
    );
  }
}

class _SettingsSwitch extends StatelessWidget {
  const _SettingsSwitch({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 15,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ],
          ),
        ),
        Switch.adaptive(
          value: value,
          onChanged: onChanged,
        ),
      ],
    );
  }
}

class _CommunicationLanguageSettings extends StatelessWidget {
  const _CommunicationLanguageSettings({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _LanguageField(
          label: 'My language',
          code: c.ownerLanguage,
          excludedCode: c.guestLanguage,
          onSelected: c.setOwnerLanguage,
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Center(
            child: IconButton(
              key: const ValueKey('swap-communication-languages'),
              tooltip: 'Swap languages',
              visualDensity: VisualDensity.compact,
              onPressed: c.swapCommunicationLanguages,
              icon: Icon(
                Icons.swap_vert_rounded,
                color: AppColors.violet,
              ),
            ),
          ),
        ),
        _LanguageField(
          label: 'Their language',
          code: c.guestLanguage,
          excludedCode: c.ownerLanguage,
          onSelected: c.setGuestLanguage,
        ),
      ],
    );
  }
}

class _LanguageField extends StatelessWidget {
  const _LanguageField({
    required this.label,
    required this.code,
    required this.excludedCode,
    required this.onSelected,
  });

  final String label;
  final String code;
  final String? excludedCode;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final language = sonioxLanguageFor(code);
    return OutlinedButton(
      key: ValueKey('communication-language-$label'),
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.textPrimary,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        backgroundColor: AppColors.fill,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      onPressed: () async {
        final selected = await showModalBottomSheet<String>(
          context: context,
          useSafeArea: true,
          isScrollControlled: true,
          backgroundColor: AppColors.bgCard,
          builder: (_) => _LanguagePickerSheet(
            title: label,
            selectedCode: code,
            excludedCode: excludedCode,
          ),
        );
        if (selected != null) onSelected(selected);
      },
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 11,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  language.label,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
          const Icon(Icons.search_rounded, size: 20),
        ],
      ),
    );
  }
}

class _LanguagePickerSheet extends StatefulWidget {
  const _LanguagePickerSheet({
    required this.title,
    required this.selectedCode,
    required this.excludedCode,
  });

  final String title;
  final String selectedCode;
  final String? excludedCode;

  @override
  State<_LanguagePickerSheet> createState() => _LanguagePickerSheetState();
}

class _LanguagePickerSheetState extends State<_LanguagePickerSheet> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final query = _query.trim().toLowerCase();
    final languages = sonioxLanguages.where((language) {
      if (language.code == widget.excludedCode) return false;
      if (query.isEmpty) return true;
      return language.code.contains(query) ||
          language.name.toLowerCase().contains(query);
    }).toList();

    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.82,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Choose ${widget.title}',
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 12),
                SearchBar(
                  hintText: 'Search language or code',
                  leading: const Icon(Icons.search_rounded),
                  onChanged: (value) => setState(() => _query = value),
                ),
              ],
            ),
          ),
          const Divider(),
          Expanded(
            child: ListView.builder(
              itemCount: languages.length,
              itemBuilder: (context, index) {
                final language = languages[index];
                final selected = language.code == widget.selectedCode;
                return ListTile(
                  title: Text(language.name),
                  subtitle: Text(language.code),
                  trailing: selected
                      ? Icon(Icons.check_rounded, color: AppColors.accent)
                      : null,
                  onTap: () => Navigator.of(context).pop(language.code),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _ApiKeyField extends StatefulWidget {
  const _ApiKeyField({
    super.key,
    required this.label,
    required this.initialValue,
    required this.onSave,
    this.keyUrl,
    this.privacyNote,
  });

  final String label;
  final String initialValue;
  final ValueChanged<String?> onSave;
  /// Page where the user creates this key.
  final String? keyUrl;
  final String? privacyNote;

  @override
  State<_ApiKeyField> createState() => _ApiKeyFieldState();
}

class _ApiKeyFieldState extends State<_ApiKeyField> {
  late final TextEditingController _controller;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void didUpdateWidget(covariant _ApiKeyField oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Sync from controller only when not mid-edit.
    if (!_dirty && oldWidget.initialValue != widget.initialValue) {
      _controller.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _commit() {
    final v = _controller.text.trim();
    widget.onSave(v.isEmpty ? null : v);
    setState(() => _dirty = false);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          v.isEmpty ? 'Cleared ${widget.label}' : 'Saved ${widget.label}',
        ),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              widget.label,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
            ),
            if (widget.keyUrl case final url?)
              TextButton(
                onPressed: () => launchUrl(
                  Uri.parse(url),
                  mode: LaunchMode.externalApplication,
                ),
                child: const Text('Get a key'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _controller,
          onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
          obscureText: true,
          textAlignVertical: TextAlignVertical.center,
          autocorrect: false,
          enableSuggestions: false,
          style: TextStyle(
            fontSize: 13,
            fontFamily: 'Menlo',
            color: AppColors.textPrimary,
          ),
          decoration: InputDecoration(
            isDense: true,
            hintText: 'Paste API key…',
            hintStyle: TextStyle(
              fontSize: 12,
              color: AppColors.textSecondary,
            ),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_controller.text.isNotEmpty)
                  IconButton(
                    tooltip: 'Clear',
                    onPressed: () {
                      _controller.clear();
                      setState(() => _dirty = true);
                      widget.onSave(null);
                      setState(() => _dirty = false);
                    },
                    icon: Icon(
                      Icons.clear_rounded,
                      size: 18,
                      color: AppColors.textSecondary,
                    ),
                  ),
              ],
            ),
          ),
          onChanged: (_) {
            if (!_dirty) setState(() => _dirty = true);
          },
          onSubmitted: (_) => _commit(),
        ),
        if (widget.privacyNote != null) ...[
          const SizedBox(height: 6),
          Text(
            widget.privacyNote!,
            style: TextStyle(
              color: AppColors.textMuted,
              fontSize: 12,
              height: 1.35,
            ),
          ),
        ],
        if (_dirty) ...[
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: AccentButton(
              label: 'Save',
              icon: Icons.save_rounded,
              expand: false,
              onPressed: _commit,
            ),
          ),
        ],
      ],
    );
  }
}

class _MossKeyField extends StatefulWidget {
  const _MossKeyField({required this.controller});
  final RecorderController controller;
  @override
  State<_MossKeyField> createState() => _MossKeyFieldState();
}

class _MossKeyFieldState extends State<_MossKeyField> {
  late final TextEditingController _text = TextEditingController(
    text: widget.controller.mossApiKeyStored ?? '',
  );
  bool _busy = false;
  String? _message;
  Future<void> _save() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await widget.controller.validateAndSaveMossApiKey(_text.text);
      if (mounted) setState(() => _message = 'MOSS API key saved');
    } catch (error) {
      if (mounted) {
        setState(
          () => _message = error is MossException ? error.message : 'Could not save. Please try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      TextField(
        key: const ValueKey('apikey-moss'),
        controller: _text,
        enabled: !_busy,
        obscureText: true,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(
          labelText: 'MOSS API Key',
          suffixIcon: widget.controller.mossApiKeyStored == null
              ? null
              : IconButton(
                  tooltip: 'Clear',
                  onPressed: _busy
                      ? null
                      : () {
                          widget.controller.clearMossApiKey();
                          _text.clear();
                          setState(() => _message = 'MOSS API key cleared');
                        },
                  icon: const Icon(Icons.clear_rounded),
                ),
        ),
        onSubmitted: (_) => _save(),
      ),
      const SizedBox(height: 12),
      Align(
        alignment: Alignment.centerRight,
        child: FilledButton(
          onPressed: _busy ? null : _save,
          child: Text(_busy ? 'Verifying…' : 'Verify & save'),
        ),
      ),
      if (_message != null) ...[const SizedBox(height: 8), Text(_message!)],
    ],
  );
}
