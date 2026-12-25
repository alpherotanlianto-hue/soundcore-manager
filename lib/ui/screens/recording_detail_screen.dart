import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:path_provider/path_provider.dart';
import 'package:scrollable_positioned_list_plus/scrollable_positioned_list_plus.dart';
import 'package:share_plus/share_plus.dart';

import '../../ai/action_service.dart';
import '../../ai/apple_speech.dart';
import '../../ai/stt_types.dart';
import '../../ai/summary_service.dart';
import '../../ai/transcript_segment.dart';
import '../../audio/ogg_opus.dart';
import '../../export/calendar_actions.dart';
import '../../export/mp3_export_service.dart';
import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/action_card.dart';
import '../widgets/inline_player.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/send_to_ai_sheet.dart';
import '../widgets/widgets.dart';
import 'recording_chat_screen.dart';

class RecordingDetailScreen extends StatefulWidget {
  const RecordingDetailScreen({
    super.key,
    required this.reference,
    this.initialSeekMs,
    this.highlightSegmentId,
  });

  final RecordingReference reference;

  /// When set (e.g. from a transcript search), the player seeks to this
  /// position and starts playing once the recording is ready.
  final int? initialSeekMs;

  /// Transcript segment to visually highlight (e.g. a search match).
  final int? highlightSegmentId;

  @override
  State<RecordingDetailScreen> createState() => _RecordingDetailScreenState();
}

class _RecordingDetailScreenState extends State<RecordingDetailScreen> {
  bool _showTranslation = false;
  bool _selectionInitialized = false;
  String? _selectedRecordingLanguage;
  int _selectedTab = 0; // 0 = Transcript, 1 = AI Summary
  bool _showOriginal = false;
  (String, String, bool)? _wordCheck;

  /// Whether different words were said in two transcripts, ignoring layout,
  /// timestamps and speaker labels. Remembers the last answer, because
  /// playback rebuilds this screen often.
  bool _wordsDiffer(String a, String b) {
    final last = _wordCheck;
    if (last != null && last.$1 == a && last.$2 == b) return last.$3;
    final prefix = RegExp(
      r'^\s*(\[[\d:]+\]\s*)?([^\s:][^:\n]{0,30}:\s)?',
      multiLine: true,
    );
    String words(String text) =>
        ActionService.normalize(text.replaceAll(prefix, ''));
    final differ = words(a) != words(b);
    _wordCheck = (a, b, differ);
    return differ;
  }
  bool _initialSeekApplied = false;

  @override
  void initState() {
    super.initState();
    if (widget.initialSeekMs != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _applyInitialSeek());
    }
  }

  Future<void> _applyInitialSeek() async {
    if (_initialSeekApplied || !mounted) return;
    final c = context.read<RecorderController>();
    final recording = c.recordingView(widget.reference);
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    _initialSeekApplied = true;
    await c.playSegmentAt(
      path,
      fileId: recording.reference.fileId,
      startMs: widget.initialSeekMs!,
    );
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _share(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('Recording file not found');
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: recording.title,
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (error) {
      _notice('Could not share. Please try again.');
    }
  }

  static String _sanitizeFileName(String name) =>
      name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();

  Future<File> _mp3OutputFile(RecordingViewData recording) async {
    final dir = await getTemporaryDirectory();
    final cacheDir = Directory('${dir.path}${Platform.pathSeparator}mp3_export');
    if (!await cacheDir.exists()) await cacheDir.create(recursive: true);
    final safeName = _sanitizeFileName(recording.title);
    return File('${cacheDir.path}${Platform.pathSeparator}$safeName.mp3');
  }

  Future<void> _shareMp3File(File file) async {
    final box = context.findRenderObject() as RenderBox?;
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: 'audio/mpeg')],
        title: 'Share MP3',
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
  }

  Future<void> _shareAsMp3(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    try {
      final playPath = await OggOpus.ensurePlayable(path);
      final output = await _mp3OutputFile(recording);
      // Reuse a previously converted MP3 unless the source changed.
      if (await output.exists() && await output.length() > 0) {
        final sourceStat = await File(playPath).stat();
        final mp3Stat = await output.stat();
        if (mp3Stat.modified.isAfter(sourceStat.modified)) {
          await _shareMp3File(output);
          return;
        }
      }
      if (!mounted) return;
      final converter = Mp3Converter(
        sourcePath: playPath,
        outputPath: output.path,
      );
      final converted = await showDialog<Mp3ConvertStatus>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _Mp3ExportDialog(converter: converter),
      );
      if (!mounted) return;
      if (converted == Mp3ConvertStatus.success) {
        await _shareMp3File(output);
      } else {
        if (await output.exists()) {
          try {
            await output.delete();
          } catch (_) {}
        }
        if (converted == Mp3ConvertStatus.failed) {
          _notice('Could not convert this recording to MP3. Please try again.');
        }
      }
    } catch (error) {
      _notice('Could not convert this recording to MP3. Please try again.');
    }
  }

  Future<void> _exportXlsx(RecordingViewData recording) async {
    final controller = context.read<RecorderController>();
    try {
      final path = await controller.exportSummaryXlsx(widget.reference);
      if (path == null || !mounted) return;
      await SharePlus.instance.share(
        ShareParams(files: [XFile(path)], title: 'Export Excel'),
      );
    } catch (_) {
      _notice('Could not export Excel. Please try again.');
    }
  }

  Future<void> _save(RecordingViewData recording) async {
    if (recording.audioLocked || recording.path == null) return;
    if (Platform.isIOS) return _share(recording);
    try {
      final destination = await getDirectoryPath(
        confirmButtonText: 'Save',
        canCreateDirectories: true,
      );
      if (destination == null || !mounted) return;
      final result = await context.read<RecorderController>().saveLocalCopies([
        recording.path!,
      ], destination);
      _notice(
        result.failed.isEmpty
            ? 'Saved recording${result.transcripts > 0 ? ' and transcript' : ''}'
            : 'Could not save. Please try again.',
      );
    } catch (error) {
      _notice('Could not save. Please try again.');
    }
  }

  Future<void> _rename(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    final c = context.read<RecorderController>();
    final typed = ExportCatalog.editableLabelFromPath(path);
    final label = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        title: 'Rename recording',
        label: 'Recording name',
        initialName: typed.isEmpty
            ? c.recordingNames[c.actionKey(recording.reference)] ?? ''
            : typed,
        maxLength: 100,
        validate: (value) {
          ExportCatalog.renamedFileName(path, value);
          return value.trim();
        },
      ),
    );
    if (label == null || !mounted) return;
    try {
      await context.read<RecorderController>().renameLocalExport(path, label);
    } catch (error) {
      _notice('Could not rename. Please check the name and try again.');
    }
  }

  Future<void> _transcribe(
    RecordingViewData recording, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    final controller = context.read<RecorderController>();
    if (recording.audioLocked ||
        recording.processing ||
        controller.fileProcessingBusy) {
      return;
    }
    final apple = controller.speechProvider == SttProvider.apple;
    if (recording.text.isNotEmpty) {
      if (apple) {
        final choice = await showDialog<(String, bool)>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Transcribe again?'),
            scrollable: true,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('On success, the current text, custom speaker names, and translation will be replaced. Existing results are kept on failure.'),
                const SizedBox(height: 20),
                _AppleTranscriptionForm(
                  reference: widget.reference,
                  initialLanguage:
                      _selectedRecordingLanguage ?? recording.sourceLanguage,
                  enabled: true,
                  retranscribing: true,
                  onLanguageChanged: (language) =>
                      _selectedRecordingLanguage = language,
                  onSubmit: (language, prepare) async =>
                      Navigator.pop(dialogContext, (language, prepare)),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
            ],
          ),
        );
        if (choice == null || !mounted) return;
        sourceLanguage = choice.$1;
        prepareLanguages = choice.$2;
      } else {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Transcribe again?'),
            content: const Text('On success, the current text, custom speaker names, and translation will be replaced. Existing results are kept on failure.'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Transcribe again'),
              ),
            ],
          ),
        );
        if (confirmed != true || !mounted) return;
      }
    }
    if (apple && sourceLanguage == null) return;
    await controller.transcribeRecording(
      widget.reference,
      sourceLanguage: apple ? sourceLanguage : null,
      prepareLanguages: apple && prepareLanguages,
    );
  }

  Future<void> _speakers(RecordingViewData recording) async {
    final path = recording.path;
    if (path == null || recording.audioLocked) return;
    final controller = context.read<RecorderController>();
    final speaker = await showModalBottomSheet<TranscriptSpeaker>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * .65,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Text(
                  'Speaker names',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                ),
              ),
              for (final speaker in controller.transcriptSpeakersForPath(path))
                ListTile(
                  title: Text(speaker.displayLabel),
                  trailing: const Icon(Icons.edit_outlined),
                  onTap: () => Navigator.pop(context, speaker),
                ),
            ],
          ),
        ),
      ),
    );
    if (speaker == null || !mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _NameDialog(
        title: 'Rename speaker',
        label: 'Speaker names',
        initialName: speaker.displayLabel,
        maxLength: 40,
        inputKey: const ValueKey('speaker-name-input'),
        validate: (value) {
          final name = value
              .trim()
              .replaceFirst(RegExp(r'[:：]\s*$'), '')
              .trimRight();
          if (name.isEmpty) throw ArgumentError('Enter a speaker name');
          return name;
        },
      ),
    );
    if (name == null || !mounted) return;
    try {
      await controller.renameTranscriptSpeaker(path, speaker.id, name);
    } catch (error) {
      _notice('Could not save the name. Please try again.');
    }
  }

  Future<void> _translate(RecordingViewData recording) async {
    final controller = context.read<RecorderController>();
    final languages = controller.appleCapabilities.translationLanguages;
    if (languages.isEmpty) {
      _notice('This device does not support Apple translation.');
      return;
    }
    final pair = await showDialog<(String, String, bool)>(
      context: context,
      builder: (_) => _TranslationDialog(
        languages: languages,
        preparedSource:
            controller.appleCapabilities.translationStatus ==
                SpeechResourceStatus.ready
            ? controller.appleSourceLanguage
            : null,
        preparedTarget:
            controller.appleCapabilities.translationStatus ==
                SpeechResourceStatus.ready
            ? controller.translationTargetLanguage
            : null,
        source: recording.sourceLanguage ?? controller.appleSourceLanguage,
        target:
            recording.translation?.targetLanguage ??
            controller.translationTargetLanguage,
      ),
    );
    if (pair == null || !mounted) return;
    if (pair.$3) {
      await controller.prepareRecordingTranslation(
        widget.reference,
        sourceLanguage: pair.$1,
        targetLanguage: pair.$2,
      );
    } else {
      await controller.translateRecording(
        widget.reference,
        sourceLanguage: pair.$1,
        targetLanguage: pair.$2,
      );
    }
    if (mounted &&
        controller.recordingView(widget.reference).translation != null) {
      setState(() => _showTranslation = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final recording = c.recordingView(widget.reference);
    if (!_selectionInitialized) {
      _selectionInitialized = true;
      _showTranslation =
          recording.live && recording.mode == SttDisplayMode.translation;
    }
    final translated = recording.translation?.text ?? '';
    final hasTranslation = translated.isNotEmpty;
    final source = normalizeSttText(recording.text);
    final rawText = recording.rawText;
    // Worth offering only when the automatic cleanup changed some words.
    final hasOriginal =
        rawText != null &&
        rawText.trim().isNotEmpty &&
        _wordsDiffer(rawText, source);
    final showOriginal = _showOriginal && hasOriginal;
    final displaySource = showOriginal ? rawText : source;
    final text = _showTranslation && hasTranslation ? translated : displaySource;
    final segments = recording.segments;
    final showSegments = !showOriginal && segments.isNotEmpty;
    final fileReady = recording.path != null && !recording.audioLocked;
    final canProcess = fileReady && !c.fileProcessingBusy && !c.isLiveSession;
    final canOfferTranslation =
        source.isNotEmpty && !recording.live && c.appleCapabilities.supported;
    final hasReaderHeader =
        recording.processing ||
        recording.error != null ||
        (source.isEmpty && translated.isEmpty) ||
        (recording.path == null && !recording.live && !recording.audioLocked);
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final hasSpeakers =
        recording.path != null &&
        c.transcriptSpeakersForPath(recording.path!).isNotEmpty;

    return Scaffold(
      key: ValueKey('recording-detail-${widget.reference.key}'),
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        actions: [
          IconButton(
            tooltip: 'Ask about this recording',
            onPressed: source.isNotEmpty
                ? () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            RecordingChatScreen(reference: widget.reference),
                      ),
                    )
                : null,
            icon: const Icon(Icons.chat_bubble_outline_rounded),
          ),
          IconButton(
            tooltip: 'Send to Claude, Gemini or another AI app',
            onPressed: source.isNotEmpty && !recording.live
                ? () => showSendToAiSheet(context, widget.reference)
                : null,
            icon: const Icon(Icons.send_rounded),
          ),
          IconButton(
            tooltip: 'Share recording',
            onPressed: fileReady ? () => _share(recording) : null,
            icon: const Icon(Icons.ios_share_rounded),
          ),
          PopupMenuButton<String>(
            tooltip: 'More actions',
            onSelected: (action) {
              switch (action) {
                case 'rename':
                  _rename(recording);
                case 'mp3':
                  _shareAsMp3(recording);
                case 'save':
                  _save(recording);
                case 'export_xlsx':
                  _exportXlsx(recording);
                case 'transcribe':
                  _transcribe(recording);
                case 'speakers':
                  _speakers(recording);
                case 'original':
                  setState(() {
                    _showOriginal = !showOriginal;
                    _showTranslation = false;
                    _selectedTab = 0;
                  });
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'rename',
                enabled: fileReady,
                child: const Text('Rename'),
              ),
              PopupMenuItem(
                value: 'mp3',
                enabled: fileReady,
                child: const Text('Share as MP3'),
              ),
              PopupMenuItem(
                value: 'save',
                enabled: fileReady,
                child: const Text('Save recording'),
              ),
              PopupMenuItem(
                value: 'export_xlsx',
                enabled: source.isNotEmpty,
                child: const Text('Export Excel'),
              ),
              if (source.isNotEmpty)
                PopupMenuItem(
                  value: 'transcribe',
                  enabled:
                      canProcess &&
                      (c.speechProvider == SttProvider.apple ||
                          c.sttConfigured),
                  child: const Text('Transcribe again'),
                ),
              if (hasSpeakers)
                PopupMenuItem(
                  value: 'speakers',
                  enabled: fileReady && !recording.processing,
                  child: const Text('Speaker names'),
                ),
              if (hasOriginal)
                PopupMenuItem(
                  value: 'original',
                  child: Text(
                    showOriginal
                        ? 'Show corrected text'
                        : 'Show uncorrected text',
                  ),
                ),
            ],
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.center,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        recording.title,
                        // Leave the text room on small screens.
                        maxLines: largeText ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.headlineMedium,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            recording.paused
                                ? 'Stopped'
                                : recording.live
                                ? (recording.provider == SttProvider.moss
                                      ? 'Recording…'
                                      : 'Live transcription')
                                : recording.recordedAt == null
                                ? 'Transcript'
                                : _recordedOn(
                                    recording.recordedAt!,
                                    showOriginal: showOriginal,
                                  ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: recording.live && !recording.paused
                                  ? AppColors.accent
                                  : AppColors.textSecondary,
                            ),
                          ),
                        ),
                        if (recording.processing) ...[
                          const SizedBox(width: 8),
                          const Tooltip(
                            message: 'Processing',
                            child: SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: PillSegments<int>(
                            segments: const [
                              ButtonSegment(
                                value: 0,
                                label: Text('Transcript'),
                              ),
                              ButtonSegment(
                                value: 1,
                                label: Text('AI Summary'),
                              ),
                            ],
                            selected: {_selectedTab},
                            onSelectionChanged: (value) =>
                                setState(() => _selectedTab = value.first),
                          ),
                        ),
                        if (canOfferTranslation) ...[
                          const SizedBox(width: 8),
                          IconButton(
                            tooltip: hasTranslation
                                ? 'Translate to another language'
                                : 'Translate',
                            onPressed: canProcess
                                ? () => _translate(recording)
                                : null,
                            icon: const Icon(Icons.translate_rounded),
                          ),
                        ],
                        IconButton(
                          tooltip: _selectedTab == 1
                              ? 'Copy summary'
                              : _showTranslation && hasTranslation
                              ? 'Copy translation'
                              : 'Copy original',
                          onPressed: _selectedTab == 1
                              ? (recording.summary == null
                                    ? null
                                    : () async {
                                        await Clipboard.setData(
                                          ClipboardData(
                                            text: summaryToPlainText(
                                              recording.summary!,
                                            ),
                                          ),
                                        );
                                        _notice('Summary copied');
                                      })
                              : text.isEmpty
                              ? null
                              : () async {
                                  await Clipboard.setData(
                                    ClipboardData(text: text),
                                  );
                                  _notice(
                                    _showTranslation && hasTranslation
                                        ? 'Translation copied'
                                        : 'Original copied',
                                  );
                                },
                          icon: const Icon(Icons.copy_outlined),
                        ),
                      ],
                    ),
                    if (hasTranslation && _selectedTab == 0) ...[
                      const SizedBox(height: 8),
                      PillSegments<bool>(
                        segments: const [
                          ButtonSegment(value: false, label: Text('Original')),
                          ButtonSegment(
                            value: true,
                            label: Text('Translation'),
                          ),
                        ],
                        selected: {_showTranslation},
                        onSelectionChanged: (value) =>
                            setState(() => _showTranslation = value.first),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: _selectedTab,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: IndexedStack(
                        index: _showTranslation && hasTranslation ? 1 : 0,
                        children: [
                          for (final translation in [false, true])
                            RecordingTextReader(
                              key: ValueKey(
                                translation
                                    ? 'translation-reader'
                                    : 'source-reader',
                              ),
                              text: translation ? translated : displaySource,
                              live: recording.live,
                              visible: translation ==
                                  (_showTranslation && hasTranslation),
                              segments: translation
                                  ? const []
                                  : (showSegments ? segments : const []),
                              speakerNames: recording.speakerNames,
                              highlightSegmentId: translation
                                  ? null
                                  : widget.highlightSegmentId,
                              highlightMs: widget.initialSeekMs,
                              onSeekSegment: translation ||
                                      !fileReady ||
                                      showOriginal
                                  ? null
                                  : (segment) => c.playSegmentAt(
                                        recording.path!,
                                        fileId: recording.reference.fileId,
                                        startMs: segment.startMs,
                                      ),
                    header: !hasReaderHeader || (translation && !hasTranslation)
                        ? null
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (recording.processing)
                                _ProcessingStatus(progress: recording.progress),
                              if (recording.error != null)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 16),
                                  child: Text(
                                    recording.error!,
                                    style: TextStyle(
                                      color: AppColors.coral,
                                      height: 1.4,
                                    ),
                                  ),
                                ),
                              if (source.isEmpty && translated.isEmpty)
                                _EmptyRecording(
                                  key: const ValueKey('empty-recording'),
                                  recording: recording,
                                  canTranscribe:
                                      canProcess &&
                                      (c.speechProvider == SttProvider.apple ||
                                          c.sttConfigured),
                                  configured: c.sttConfigured,
                                  onTranscribe: () => _transcribe(recording),
                                  appleForm:
                                      c.speechProvider == SttProvider.apple
                                      ? _AppleTranscriptionForm(
                                          reference: widget.reference,
                                          initialLanguage:
                                              _selectedRecordingLanguage ??
                                              recording.sourceLanguage,
                                          enabled: canProcess,
                                          onLanguageChanged: (language) =>
                                              _selectedRecordingLanguage =
                                                  language,
                                          onSubmit: (language, prepare) =>
                                              _transcribe(
                                                recording,
                                                sourceLanguage: language,
                                                prepareLanguages: prepare,
                                              ),
                                        )
                                      : null,
                                ),
                              if (recording.path == null &&
                                  !recording.live &&
                                  !recording.audioLocked)
                                _DeviceDownload(recording: recording),
                            ],
                          ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                Builder(
                  builder: (context) => SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 20),
                    child: Column(
                      children: [
                        if (source.isNotEmpty && !recording.live)
                          _ActionsPanel(reference: widget.reference),
                        _SummaryPanel(reference: widget.reference),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: recording.live || recording.audioLocked
          ? _LiveControls(recording: recording)
          : fileReady
          ? Material(
              color: AppColors.bgCard,
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(28),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 6, 24, 10),
                  child: Center(
                    heightFactor: 1,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: InlinePlayer(
                        path: recording.path!,
                        fileId: recording.reference.fileId,
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
    );
  }
}

/// Modal progress dialog for an MP3 conversion. Runs [Mp3Converter] in
/// initState and pops with the resulting [Mp3ConvertStatus].
class _Mp3ExportDialog extends StatefulWidget {
  const _Mp3ExportDialog({required this.converter});

  final Mp3Converter converter;

  @override
  State<_Mp3ExportDialog> createState() => _Mp3ExportDialogState();
}

class _Mp3ExportDialogState extends State<_Mp3ExportDialog> {
  int _processedMs = 0;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    final status = await widget.converter.run(onProgress: (ms) {
      if (mounted && !_finished) setState(() => _processedMs = ms);
    });
    if (!mounted || _finished) return;
    _finished = true;
    Navigator.of(context).pop(status);
  }

  Future<void> _cancel() async {
    if (_finished) return;
    _finished = true;
    await widget.converter.cancel();
    final output = File(widget.converter.outputPath);
    if (await output.exists()) {
      try {
        await output.delete();
      } catch (_) {}
    }
    if (mounted) Navigator.of(context).pop(Mp3ConvertStatus.cancelled);
  }

  @override
  Widget build(BuildContext context) {
    final seconds = _processedMs ~/ 1000;
    return AlertDialog(
      title: const Text('Converting to MP3'),
      content: Row(
        children: [
          const SizedBox.square(
            dimension: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              seconds > 0 ? 'Processed $seconds s of audio…' : 'Preparing…',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: _cancel, child: const Text('Cancel')),
      ],
    );
  }
}


/// To-dos found in this recording.
class _ActionsPanel extends StatelessWidget {
  const _ActionsPanel({required this.reference});

  final RecordingReference reference;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final inbox = c.actionInbox;
    final key = c.actionKey(reference);
    final items = inbox.forRecording(key);
    final scanning = inbox.isScanning(key) && inbox.errorFor(key) == null;
    final error = inbox.errorFor(key);
    void scan() => inbox.scan(key, manual: true);

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  Icons.checklist_rounded,
                  color: AppColors.accent,
                  size: 18,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'To-dos',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                  ),
                ),
                if (scanning)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (inbox.isScanned(key))
                  IconButton(
                    tooltip: 'Look for to-dos again',
                    onPressed: scan,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                  )
                else
                  FilledButton.icon(
                    key: const ValueKey('find-actions'),
                    onPressed: scan,
                    icon: const Icon(Icons.search_rounded, size: 16),
                    label: const Text('Find to-dos'),
                  ),
              ],
            ),
            if (error != null)
              Text(
                error,
                style: TextStyle(color: AppColors.coral, fontSize: 13),
              )
            else if (items.isEmpty && !scanning && inbox.isScanned(key))
              Text(
                'No to-dos in this recording.',
                style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
              ),
            const SizedBox(height: 6),
            for (final item in items)
              ActionCard(
                key: ValueKey(item.id),
                item: item,
                showSource: false,
              ),
          ],
        ),
      ),
    );
  }
}

/// Optional AI summary shown above the transcript once a transcript exists.
class _SummaryPanel extends StatelessWidget {
  const _SummaryPanel({required this.reference});

  final RecordingReference reference;

  Future<void> _startSummarize(BuildContext context, RecorderController c) async {
    final template = await showModalBottomSheet<SummaryTemplate>(
      context: context,
      useSafeArea: true,
      builder: (_) => const _TemplatePickerSheet(),
    );
    if (template == null || !context.mounted) return;
    await c.summarizeRecording(reference, template: template);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final recording = c.recordingView(reference);
    final source = normalizeSttText(recording.text);
    final hasText = source.trim().isNotEmpty;
    final summary = recording.summary;
    final error = recording.summaryError;
    final busy = recording.summarizing;

    if (!hasText && summary == null && error == null && !busy) {
      return const SizedBox.shrink();
    }

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: AppColors.bgCard,
              borderRadius: BorderRadius.circular(AppTheme.cardRadius),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_rounded,
                      color: AppColors.accent,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'AI Summary',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 16,
                        ),
                      ),
                    ),
                    if (hasText && summary == null && !busy)
                      FilledButton.icon(
                        key: const ValueKey('summarize-recording'),
                        onPressed: () => _startSummarize(context, c),
                        icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                        label: const Text('Summarize'),
                      )
                    else if (summary != null && !busy)
                      IconButton(
                        tooltip: 'Re-summarize',
                        onPressed: () => _startSummarize(context, c),
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                      ),
                  ],
                ),
                if (busy) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Summarizing…',
                          style: TextStyle(color: AppColors.textSecondary),
                        ),
                      ),
                    ],
                  ),
                ] else if (error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    error,
                    style: TextStyle(
                      color: AppColors.coral,
                      fontSize: 13,
                      height: 1.4,
                    ),
                  ),
                  if (hasText) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => _startSummarize(context, c),
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('Retry'),
                      ),
                    ),
                  ],
                ] else if (summary != null) ...[
                  SelectionArea(
                    child: _SummaryBody(
                      summary: summary,
                      // The to-do panel above shows the same things with real
                      // dates.
                      showActions: c.actionInbox
                          .forRecording(c.actionKey(reference))
                          .isEmpty,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SummaryBody extends StatelessWidget {
  const _SummaryBody({required this.summary, required this.showActions});

  final bool showActions;
  final RecordingSummary summary;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (summary.humanReviewRequired) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.amber.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline_rounded, size: 16, color: AppColors.amber),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Needs a quick human check',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.amber,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (summary.title != null) ...[
          const SizedBox(height: 12),
          Text(
            summary.title!,
            style: Theme.of(context).textTheme.titleLarge,
          ),
        ],
        const SizedBox(height: 10),
        _SummarySection(
          title: 'Summary',
          child: Text(
            summary.summary,
            style: TextStyle(
              fontSize: (15 *
                      context
                          .watch<RecorderController>()
                          .transcriptScale)
                  .roundToDouble(),
              height: 1.5,
            ),
          ),
        ),
        if (summary.keyPoints.isNotEmpty)
          _SummarySection(
            title: 'Key takeaways',
            child: _BulletList(items: summary.keyPoints),
          ),
        if (summary.contentSections.isNotEmpty)
          _SummarySection(
            title: 'Content',
            child: _ContentSections(sections: summary.contentSections),
          ),
        if (summary.tables.isNotEmpty)
          _SummarySection(
            title: 'Data visualization',
            child: _TablesSection(tables: summary.tables, charts: summary.charts),
          ),
        if (summary.decisions.isNotEmpty)
          _SummarySection(
            title: 'Decisions',
            child: _BulletList(items: summary.decisions),
          ),
        if (showActions && summary.actions.isNotEmpty)
          _SummarySection(
            title: 'Action Items',
            trailing: TextButton.icon(
              key: const ValueKey('add-all-actions'),
              onPressed: () => addActionsToCalendar(context, summary.actions),
              icon: const Icon(Icons.playlist_add_rounded, size: 16),
              label: const Text('Add all to calendar'),
            ),
            child: _ActionList(actions: summary.actions),
          ),
        if (summary.uncertainties.isNotEmpty)
          _SummarySection(
            title: 'Uncertainties',
            child: _BulletList(items: summary.uncertainties),
          ),
      ],
    );
  }
}

class _SummarySection extends StatelessWidget {
  const _SummarySection({
    required this.title,
    required this.child,
    this.trailing,
  });

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textSecondary,
                ),
              ),
            ),
            if (trailing != null) trailing!,
          ],
        ),
        const SizedBox(height: 4),
        child,
      ],
    ),
  );
}

class _BulletList extends StatelessWidget {
  const _BulletList({required this.items});

  final List<String> items;

  @override
  Widget build(BuildContext context) {
    final scale = context.watch<RecorderController>().transcriptScale;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final item in items)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              '• $item',
              style: TextStyle(
                fontSize: (15 * scale).roundToDouble(),
                height: 1.5,
              ),
            ),
          ),
      ],
    );
  }
}

class _ActionList extends StatelessWidget {
  const _ActionList({required this.actions});

  final List<SummaryAction> actions;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final action in actions)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                action.task,
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              if (action.owner != null)
                Text(
                  'Owner: ${action.owner}',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
              if (action.dueDate != null)
                Text(
                  'Due: ${action.dueDate}',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
              const SizedBox(height: 2),
              Text(
                '“${action.evidence}”',
                style: TextStyle(
                  fontSize: 12,
                  fontStyle: FontStyle.italic,
                  color: AppColors.textMuted,
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: ValueKey('add-action-${action.task}'),
                  onPressed: () => addActionsToCalendar(context, [action]),
                  icon: const Icon(Icons.calendar_month_rounded, size: 16),
                  label: const Text('Add to calendar'),
                ),
              ),
            ],
          ),
        ),
    ],
  );
}

class _ContentSections extends StatelessWidget {
  const _ContentSections({required this.sections});

  final List<SummaryContentSection> sections;

  @override
  Widget build(BuildContext context) {
    final scale = context.watch<RecorderController>().transcriptScale;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final s in sections) ...[
          Text(
            s.title,
            style: TextStyle(
              fontSize: (15 * scale).roundToDouble(),
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            s.content,
            style: TextStyle(
              fontSize: (15 * scale).roundToDouble(),
              height: 1.5,
            ),
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}

class _TablesSection extends StatelessWidget {
  const _TablesSection({required this.tables, required this.charts});

  final List<SummaryTable> tables;
  final List<SummaryChart> charts;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final t in tables) ...[
        Text(
          t.title,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        _SimpleTable(table: t),
        const SizedBox(height: 14),
      ],
      for (var i = 0; i < charts.length; i++)
        _ChartNote(index: i, chart: charts[i], tables: tables),
    ],
  );
}

class _SimpleTable extends StatelessWidget {
  const _SimpleTable({required this.table});

  final SummaryTable table;

  @override
  Widget build(BuildContext context) {
    final maxCols = table.headers.length;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Table(
        border: TableBorder.all(color: AppColors.border, width: 1),
        defaultColumnWidth: const IntrinsicColumnWidth(),
        children: [
          TableRow(
            children: [
              for (final h in table.headers)
                Padding(
                  padding: const EdgeInsets.all(6),
                  child: Text(
                    h,
                    style: const TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
          for (final row in table.rows)
            TableRow(
              children: [
                for (var c = 0; c < maxCols; c++)
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(
                      c < row.length ? row[c] : '',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ChartNote extends StatelessWidget {
  const _ChartNote({
    required this.index,
    required this.chart,
    required this.tables,
  });

  final int index;
  final SummaryChart chart;
  final List<SummaryTable> tables;

  @override
  Widget build(BuildContext context) {
    final table = chart.tableIndex >= 0 && chart.tableIndex < tables.length
        ? tables[chart.tableIndex]
        : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Exhibit ${index + 1}: ${chart.title} (${chart.type})',
            style: TextStyle(
              fontSize: 12,
              fontStyle: FontStyle.italic,
              color: AppColors.textSecondary,
            ),
          ),
          if (table != null) _BarChart(table: table),
        ],
      ),
    );
  }
}

class _BarChart extends StatelessWidget {
  const _BarChart({required this.table});

  final SummaryTable table;

  double _value(List<String> row, int col) =>
      double.tryParse(
        (row.length > col ? row[col] : '').replaceAll(RegExp(r'[^0-9.\-]'), ''),
      ) ??
      0;

  @override
  Widget build(BuildContext context) {
    if (table.headers.isEmpty || table.rows.isEmpty) {
      return const SizedBox.shrink();
    }
    final valueCol = table.headers.length - 1;
    var max = 0.0;
    for (final r in table.rows) {
      final v = _value(r, valueCol);
      if (v > max) max = v;
    }
    if (max <= 0) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final r in table.rows)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                SizedBox(
                  width: 90,
                  child: Text(
                    r.isNotEmpty ? r[0] : '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: _value(r, valueCol) / max,
                      minHeight: 10,
                      color: AppColors.textPrimary,
                      backgroundColor: AppColors.border,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  r.length > valueCol ? r[valueCol] : '',
                  style: const TextStyle(fontSize: 11),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class _TemplatePickerSheet extends StatelessWidget {

  const _TemplatePickerSheet();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Summarize with…',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            for (final template in SummaryTemplate.values)
              ListTile(
                leading: Icon(_templateIcon(template), color: AppColors.accent),
                title: Text(_templateLabel(template)),
                subtitle: Text(_templateHint(template)),
                onTap: () => Navigator.pop(context, template),
              ),
          ],
        ),
      ),
    );
  }
}

String _templateLabel(SummaryTemplate template) => switch (template) {
  SummaryTemplate.meeting => 'Meeting',
  SummaryTemplate.lecture => 'Lecture',
  SummaryTemplate.interview => 'Interview',
  SummaryTemplate.general => 'General',
};

String _templateHint(SummaryTemplate template) => switch (template) {
  SummaryTemplate.meeting => 'Decisions and action items',
  SummaryTemplate.lecture => 'Key concepts, terms and definitions',
  SummaryTemplate.interview => 'Key questions, answers and quotes',
  SummaryTemplate.general => 'Overview, key points, decisions, next steps',
};

IconData _templateIcon(SummaryTemplate template) => switch (template) {
  SummaryTemplate.meeting => Icons.groups_rounded,
  SummaryTemplate.lecture => Icons.school_rounded,
  SummaryTemplate.interview => Icons.forum_rounded,
  SummaryTemplate.general => Icons.notes_rounded,
};




/// Paragraphs are created lazily, with independent source/translation positions.
class RecordingTextReader extends StatefulWidget {
  const RecordingTextReader({
    super.key,
    required this.text,
    required this.live,
    this.visible = true,
    this.header,
    this.segments = const [],
    this.speakerNames = const {},
    this.highlightSegmentId,
    this.highlightMs,
    this.onSeekSegment,
  });
  final String text;
  final bool live;
  final bool visible;
  final Widget? header;
  final List<TranscriptSegment> segments;

  /// User-assigned speaker names, keyed by speaker id.
  final Map<String, String> speakerNames;

  /// A segment to visually highlight (e.g. a search match).
  final int? highlightSegmentId;

  /// Start of the paragraph to highlight within that segment.
  final int? highlightMs;
  final void Function(TranscriptSegment segment)? onSeekSegment;

  @override
  State<RecordingTextReader> createState() => _RecordingTextReaderState();
}

class _RecordingTextReaderState extends State<RecordingTextReader> {
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();
  ScrollPosition? _scrollPosition;
  bool _following = true;
  bool _followPlayback = true;
  int? _lastActiveIndex;
  int _lastSeekRevision = 0;
  bool _pendingSeekJump = false;
  late List<String> _paragraphs;

  /// The segments as shown: long ones split into paragraphs.
  late List<TranscriptSegment> _parts;

  /// The font scale that [_parts] were made for.
  late double _scale;

  void _splitSegments() {
    _parts = [
      for (final segment in widget.segments)
        ...readingParts(segment, scale: _scale),
    ];
  }

  int get _headerOffset => widget.header == null ? 0 : 1;

  int get _itemCount {
    final useSegments = _parts.isNotEmpty;
    final contentCount = useSegments
        ? _parts.length
        : _paragraphs.length;
    return contentCount + _headerOffset;
  }

  /// The list index of the paragraph to highlight, or null.
  int? get _highlightIndex {
    final id = widget.highlightSegmentId;
    if (id == null) return null;
    final ms = widget.highlightMs;
    var i = ms == null
        ? -1
        : _parts.lastIndexWhere((s) => s.id == id && s.startMs <= ms);
    if (i < 0) i = _parts.indexWhere((s) => s.id == id);
    return i < 0 ? null : i + _headerOffset;
  }

  /// Whether [listIndex] is comfortably inside the viewport (not about to
  /// leave it). Returns false for items that are off-screen / not laid out.
  bool _comfortablyVisible(int listIndex) {
    for (final p in _itemPositionsListener.itemPositions.value) {
      if (p.index == listIndex) {
        return p.itemLeadingEdge >= 0.0 && p.itemTrailingEdge <= 0.9;
      }
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _paragraphs = _split(widget.text);
    _scale = context.read<RecorderController>().transcriptScale;
    _splitSegments();
    _follow();
    _scheduleHighlightScroll();
  }

  void _scheduleHighlightScroll() {
    if (widget.highlightSegmentId == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToHighlight());
  }

  void _scrollToHighlight() {
    if (!mounted) return;
    final index = _highlightIndex;
    if (index == null || !_itemScrollController.isAttached) return;
    _itemScrollController.scrollTo(
      index: index,
      alignment: 0.15,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeInOut,
    );
  }

  static List<String> _split(String text) {
    final paragraphs = <String>[];
    for (final line in text.split(RegExp(r'\n+'))) {
      if (line.trim().isEmpty) continue;
      // Some services emit an entire recording as one line. Bound paragraph
      // size too, so a long unpunctuated transcript still lays out lazily.
      var runes = line.runes.toList();
      while (runes.length > 1200) {
        var end = 1200;
        for (var index = 1199; index > 800; index--) {
          if (' 。！？.!?'.runes.contains(runes[index])) {
            end = index + 1;
            break;
          }
        }
        paragraphs.add(String.fromCharCodes(runes.take(end)));
        runes = runes.sublist(end);
      }
      if (runes.isNotEmpty) paragraphs.add(String.fromCharCodes(runes));
    }
    return paragraphs;
  }

  @override
  void didUpdateWidget(RecordingTextReader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.segments, widget.segments)) {
      _splitSegments();
    }
    if (oldWidget.text != widget.text) {
      _paragraphs = _split(widget.text);
      _follow();
    } else if (!oldWidget.visible && widget.visible) {
      _follow();
    }
  }

  void _follow([int remaining = 6]) {
    if (!widget.live || !widget.visible || !_following) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final position = _scrollPosition;
      if (!mounted ||
          !_itemScrollController.isAttached ||
          position == null ||
          !position.hasContentDimensions ||
          !_following ||
          !widget.visible) {
        return;
      }
      // Scroll by extent: aligning the last item by index puts its top edge at
      // the bottom of the viewport, which hides the newest text.
      final target = position.maxScrollExtent;
      if ((position.pixels - target).abs() < 1) return;
      position.jumpTo(target);
      // Lazy variable-height paragraphs can refine their extent after a jump.
      if (remaining > 0) _follow(remaining - 1);
    });
  }

  /// The list index of the paragraph being played.
  int? _activeIndex(RecorderController controller) {
    final segments = _parts;
    if (segments.isEmpty || controller.duration <= Duration.zero) return null;
    final posMs = controller.position.inMilliseconds;
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      final end = segment.endMs > segment.startMs
          ? segment.endMs
          : segment.startMs + 1000;
      if (posMs >= segment.startMs && posMs < end) {
        return i + _headerOffset;
      }
    }
    return null;
  }

  /// Scrolls the active (playing) segment near the top of the viewport using
  /// the index-based controller, so off-screen segments are handled too.
  void _scrollToActiveSegment(int index) {
    if (!_itemScrollController.isAttached) return;
    _itemScrollController.scrollTo(
      index: index,
      alignment: 0.1,
      duration: const Duration(milliseconds: 400),
      curve: Curves.easeInOut,
    );
  }

  /// Instantly jumps to [index] (used after a seek, so the transcript does
  /// not lag behind the audio).
  void _jumpToActiveSegment(int index) {
    if (!_itemScrollController.isAttached) return;
    _itemScrollController.jumpTo(index: index, alignment: 0.1);
  }

  /// Whether the list is scrolled to (or near) the very bottom.
  bool _atBottom() {
    for (final p in _itemPositionsListener.itemPositions.value) {
      if (p.index == _itemCount - 1 && p.itemTrailingEdge <= 1.0) {
        return true;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<RecorderController>();
    if (controller.transcriptScale != _scale) {
      _scale = controller.transcriptScale;
      _splitSegments();
    }
    final activeIndex = _activeIndex(controller);
    final highlightIndex = _highlightIndex;
    if (controller.seekRevision != _lastSeekRevision) {
      _lastSeekRevision = controller.seekRevision;
      // A seek happened: re-enable following and jump (no animation) so the
      // transcript does not lag behind the audio.
      _followPlayback = true;
      _pendingSeekJump = true;
    }
    if (activeIndex != _lastActiveIndex) {
      _lastActiveIndex = activeIndex;
      if (!widget.live &&
          controller.isPlaying &&
          _followPlayback &&
          activeIndex != null &&
          !_comfortablyVisible(activeIndex)) {
        if (_pendingSeekJump) {
          _jumpToActiveSegment(activeIndex);
        } else {
          _scrollToActiveSegment(activeIndex);
        }
      }
    }
    _pendingSeekJump = false;
    final useSegments = _parts.isNotEmpty;
    final itemCount = _itemCount;

    return Stack(
      children: [
        NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.depth != 0) return false;
            if (notification.direction == ScrollDirection.idle) return false;
            if (widget.live) {
              final following = notification.direction == ScrollDirection.forward
                  ? false
                  : _atBottom();
              if (_following != following) {
                setState(() => _following = following);
              }
            } else if (controller.isPlaying) {
              if (_followPlayback) {
                setState(() => _followPlayback = false);
              } else {
                // Re-enable following when the user scrolls back near the
                // active segment.
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted || _followPlayback) return;
                  final active = _lastActiveIndex;
                  if (active != null && _comfortablyVisible(active)) {
                    setState(() => _followPlayback = true);
                  }
                });
              }
            }
            return false;
          },
          child: SelectionArea(
            child: ScrollablePositionedList.builder(
              key: ValueKey('recording-text-scroll-${widget.key}'),
              itemScrollController: _itemScrollController,
              itemPositionsListener: _itemPositionsListener,
              padding: EdgeInsets.fromLTRB(8, 4, 8, widget.live ? 80 : 20),
              itemCount: itemCount,
              itemBuilder: (context, index) {
                final segmentIndex = index - _headerOffset;
                final item = Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: EdgeInsets.only(
                          bottom: (widget.header != null && index == 0) ||
                                  index == itemCount - 1
                              ? 0
                              : 8,
                        ),
                        child: widget.header != null && index == 0
                            ? Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                child: widget.header!,
                              )
                            : useSegments
                            ? _SegmentTile(
                                segment: _parts[segmentIndex],
                                speakerNames: widget.speakerNames,
                                continued:
                                    segmentIndex > 0 &&
                                    _parts[segmentIndex - 1].id ==
                                        _parts[segmentIndex].id,
                                active: index == activeIndex,
                                highlighted: index == highlightIndex,
                                onSeek: widget.onSeekSegment == null
                                    ? null
                                    : () => widget.onSeekSegment!(
                                          _parts[segmentIndex],
                                        ),
                              )
                            : Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                child: Text(
                                  _paragraphs[segmentIndex],
                                  style: TextStyle(
                                    fontSize:
                                        (18 * controller.transcriptScale)
                                            .roundToDouble(),
                                    height: 1.65,
                                    color: AppColors.textPrimary,
                                  ),
                                ),
                              ),
                      ),
                    ),
                  ),
                );
                // The list passes its own outer context to itemBuilder, so
                // look the scroll position up from inside an item.
                return Builder(
                  builder: (itemContext) {
                    _scrollPosition = Scrollable.maybeOf(itemContext)?.position;
                    return item;
                  },
                );
              },
            ),
          ),
        ),
        if (widget.live && !_following)
          Positioned(
            right: 20,
            bottom: 16,
            child: FilledButton.icon(
              key: const ValueKey('follow-latest'),
              onPressed: () {
                setState(() => _following = true);
                _follow();
              },
              icon: const Icon(Icons.arrow_downward_rounded),
              label: const Text('Latest'),
            ),
          ),
        if (!widget.live &&
            controller.isPlaying &&
            !_followPlayback &&
            activeIndex != null)
          Positioned(
            right: 20,
            bottom: 16,
            child: FilledButton.icon(
              key: const ValueKey('follow-active'),
              onPressed: () {
                setState(() => _followPlayback = true);
                _scrollToActiveSegment(_lastActiveIndex ?? activeIndex);
              },
              icon: const Icon(Icons.vertical_align_top_rounded),
              label: const Text('Follow'),
            ),
          ),
      ],
    );
  }
}

String _recordedOn(DateTime recordedAt, {required bool showOriginal}) {
  String pad(int v) => v.toString().padLeft(2, '0');
  final date =
      '${recordedAt.year}/${pad(recordedAt.month)}/${pad(recordedAt.day)} '
      '${pad(recordedAt.hour)}:${pad(recordedAt.minute)}';
  return 'Recorded on $date${showOriginal ? ' · uncorrected text' : ''}';
}

class _SegmentTile extends StatelessWidget {
  const _SegmentTile({
    required this.segment,
    required this.active,
    this.speakerNames = const {},
    this.highlighted = false,
    this.continued = false,
    this.onSeek,
  });

  final TranscriptSegment segment;
  final Map<String, String> speakerNames;
  final bool active;
  final bool highlighted;

  /// Whether this goes on from the paragraph above, so the speaker is known.
  final bool continued;
  final VoidCallback? onSeek;

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<RecorderController>();
    final fontSize = (18 * controller.transcriptScale).roundToDouble();
    final label = continued
        ? ''
        : speakerLabel(segment.speaker, speakerNames);
    final time = formatTimestampMs(segment.startMs);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: BoxDecoration(
        color: highlighted
            ? AppColors.amber.withValues(alpha: 0.18)
            : active
            ? AppColors.bgCard
            : Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        border: highlighted
            ? Border.all(color: AppColors.amber.withValues(alpha: 0.5))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: onSeek,
            borderRadius: BorderRadius.circular(12),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                children: [
                  if (label.isNotEmpty) ...[
                    Icon(
                      Icons.circle,
                      size: 9,
                      color: _speakerColor(segment.speaker),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Text(
                    time.substring(1, time.length - 1),
                    style: TextStyle(
                      color: active ? AppColors.accent : AppColors.textMuted,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
          _segmentBody(fontSize, controller.position.inMilliseconds),
        ],
      ),
    );
  }

  /// The same speaker keeps the same colour through a recording.
  static Color _speakerColor(String speaker) {
    final colors = [
      AppColors.accent,
      AppColors.amber,
      AppColors.mint,
      AppColors.violet,
      AppColors.coral,
    ];
    final number = int.tryParse(speaker);
    return colors[(number == null ? speaker.hashCode : number - 1) %
        colors.length];
  }

  /// Renders the segment text. In the playing segment the word being said is
  /// coloured; its weight stays the same so that lines do not reflow. Without
  /// real word times a guess would run ahead or behind, so nothing is.
  Widget _segmentBody(double fontSize, int posMs) {
    final baseStyle = TextStyle(
      fontSize: fontSize,
      height: 1.55,
      color: AppColors.textPrimary,
    );
    final words = active && segment.hasWordTimes
        ? segmentWords(segment)
        : const <TranscriptWord>[];
    if (words.isEmpty) return Text(segment.text, style: baseStyle);
    final saidStyle = baseStyle.copyWith(color: AppColors.accent);
    return Text.rich(
      TextSpan(
        children: [
          for (final word in words)
            TextSpan(
              text: word.text,
              style: posMs >= word.startMs && posMs < word.endMs
                  ? saidStyle
                  : baseStyle,
            ),
        ],
      ),
    );
  }
}

class _LiveControls extends StatelessWidget {
  const _LiveControls({required this.recording});
  final RecordingViewData recording;
  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    return Material(
      color: AppColors.bgCard,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  recording.live
                      ? (recording.paused ? 'Stopped' : 'Recording…')
                      : 'Saving recording',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
              ),
              if (recording.error != null)
                IconButton(
                  tooltip: 'View processing error',
                  color: AppColors.coral,
                  icon: const Icon(Icons.error_outline_rounded),
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('Processing not finished'),
                      scrollable: true,
                      content: Text(recording.error!),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Close'),
                        ),
                      ],
                    ),
                  ),
                ),
              if (recording.live && c.recording)
                FilledButton.icon(
                  key: const ValueKey('pause-recording'),
                  onPressed: c.phase == AppPhase.busy ? null : c.pauseRecord,
                  icon: const Icon(Icons.stop_rounded),
                  label: const Text('Stop'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyRecording extends StatelessWidget {
  const _EmptyRecording({
    super.key,
    required this.recording,
    required this.canTranscribe,
    required this.configured,
    required this.onTranscribe,
    this.appleForm,
  });
  final RecordingViewData recording;
  final bool canTranscribe;
  final bool configured;
  final VoidCallback onTranscribe;
  final Widget? appleForm;
  @override
  Widget build(BuildContext context) {
    final local = recording.path != null;
    final message = recording.processing
        ? 'Generating transcript'
        : recording.live
        ? (!recording.transcriptionEnabled
              ? 'Auto transcription is off'
              : !recording.speechReady
              ? (recording.provider == SttProvider.apple
                    ? 'Download and prepare speech languages in Settings'
                    : 'Configure ${recording.provider.label} in Settings')
              : recording.provider == SttProvider.moss
              ? 'Text is generated after recording ends'
              : 'Start speaking and the text will appear here')
        : !local
        ? 'Download the recording to play and transcribe it'
        : !configured && appleForm == null
        ? 'Set up a speech service in Settings to transcribe'
        : 'This recording has no transcript yet';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 16,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
          if (local && !recording.live && appleForm != null) ...[
            const SizedBox(height: 20),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: appleForm!,
            ),
          ] else if (local && !recording.live && !recording.processing) ...[
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: canTranscribe ? onTranscribe : null,
              icon: const Icon(Icons.subtitles_outlined),
              label: const Text('Transcribe recording'),
            ),
          ],
        ],
      ),
    );
  }
}

/// A manual recording choice is independent of the next-live-recording settings.
class _AppleTranscriptionForm extends StatefulWidget {
  const _AppleTranscriptionForm({
    required this.reference,
    required this.initialLanguage,
    required this.enabled,
    required this.onLanguageChanged,
    required this.onSubmit,
    this.retranscribing = false,
  });

  final RecordingReference reference;
  final String? initialLanguage;
  final bool enabled;
  final bool retranscribing;
  final ValueChanged<String> onLanguageChanged;
  final Future<void> Function(String language, bool prepareLanguages) onSubmit;

  @override
  State<_AppleTranscriptionForm> createState() =>
      _AppleTranscriptionFormState();
}

class _AppleTranscriptionFormState extends State<_AppleTranscriptionForm> {
  String? _language;
  SpeechResourceStatus? _status;
  bool _checking = false;
  bool _submitting = false;
  String? _error;
  int _requestRevision = 0;

  static String _normalized(String value) =>
      value.replaceAll('_', '-').toLowerCase();

  String? _supportedLanguage(String? code) {
    if (code == null) return null;
    final languages = context
        .read<RecorderController>()
        .appleCapabilities
        .speechLanguages;
    return languages
        .where((language) => _normalized(language.code) == _normalized(code))
        .firstOrNull
        ?.code;
  }

  @override
  void initState() {
    super.initState();
    _initializeLanguage();
  }

  @override
  void didUpdateWidget(_AppleTranscriptionForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_language == null) _initializeLanguage();
  }

  void _initializeLanguage() {
    final known = _supportedLanguage(widget.initialLanguage);
    if (known == null) return;
    _language = known;
    _checkLanguage();
  }

  Future<void> _checkLanguage() async {
    final language = _language;
    if (language == null) return;
    final revision = ++_requestRevision;
    setState(() {
      _checking = true;
      _status = null;
      _error = null;
    });
    try {
      final status = await context
          .read<RecorderController>()
          .recordingSpeechStatus(language);
      if (!mounted || revision != _requestRevision || language != _language) {
        return;
      }
      setState(() {
        _checking = false;
        _status = status;
      });
    } catch (_) {
      if (!mounted || revision != _requestRevision || language != _language) {
        return;
      }
      setState(() {
        _checking = false;
        _error = 'Could not check the language. Please try again.';
      });
    }
  }

  void _selectLanguage(String language) {
    setState(() => _language = language);
    widget.onLanguageChanged(language);
    _checkLanguage();
  }

  Future<void> _submit() async {
    final language = _language;
    if (language == null ||
        _checking ||
        _submitting ||
        _status == null ||
        _status == SpeechResourceStatus.unsupported) {
      return;
    }
    final c = context.read<RecorderController>();
    if (!widget.enabled ||
        c.fileProcessingBusy ||
        c.recordingView(widget.reference).audioLocked ||
        c.speechProvider != SttProvider.apple) {
      return;
    }
    widget.onLanguageChanged(language);
    setState(() => _submitting = true);
    try {
      await widget.onSubmit(
        language,
        _status == SpeechResourceStatus.needsDownload,
      );
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
        if (!widget.retranscribing) await _checkLanguage();
      }
    }
  }

  @override
  void dispose() {
    _requestRevision++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final languages = c.appleCapabilities.speechLanguages;
    final selected = _supportedLanguage(_language);
    final enabled =
        widget.enabled &&
        !c.fileProcessingBusy &&
        !c.recordingView(widget.reference).audioLocked &&
        c.speechProvider == SttProvider.apple;
    final canSubmit =
        enabled &&
        selected != null &&
        !_checking &&
        !_submitting &&
        (_status == SpeechResourceStatus.ready ||
            _status == SpeechResourceStatus.needsDownload);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        KeyedSubtree(
          key: ValueKey(
            'recording-language-${widget.retranscribing ? 'retranscribe' : 'transcribe'}',
          ),
          child: DropdownButtonFormField<String>(
            key: ValueKey(selected),
            initialValue: selected,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Recording language'),
            hint: const Text('Choose recording language'),
            items: [
              for (final language in languages)
                DropdownMenuItem(
                  value: language.code,
                  child: Text(language.name, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: enabled && !_submitting && languages.isNotEmpty
                ? (language) {
                    if (language != null) _selectLanguage(language);
                  }
                : null,
          ),
        ),
        if (_checking) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Checking language…',
                  style: TextStyle(color: AppColors.textSecondary),
                ),
              ),
            ],
          ),
        ] else if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: TextStyle(color: AppColors.coral)),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: enabled ? _checkLanguage : null,
              child: const Text('Retry'),
            ),
          ),
        ] else if (_status == SpeechResourceStatus.unsupported) ...[
          const SizedBox(height: 12),
          Text(
            'This recording language is not supported. Choose another language.',
            style: TextStyle(color: AppColors.textSecondary),
          ),
        ] else if (languages.isEmpty) ...[
          const SizedBox(height: 12),
          Text(
            c.appleCapabilitiesLoading
                ? 'Getting supported languages…'
                : c.appleSetupError ?? 'Apple on-device transcription is currently unavailable.',
            style: TextStyle(color: AppColors.textSecondary),
          ),
          if (!c.appleCapabilitiesLoading)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: enabled ? c.refreshAppleCapabilities : null,
                child: const Text('Check again'),
              ),
            ),
        ],
        const SizedBox(height: 20),
        FilledButton.icon(
          key: ValueKey(
            'apple-${widget.retranscribing ? 'retranscribe' : 'transcribe'}',
          ),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: canSubmit ? _submit : null,
          icon: Icon(
            _status == SpeechResourceStatus.needsDownload
                ? Icons.download_rounded
                : Icons.subtitles_outlined,
          ),
          label: Text(
            _submitting
                ? 'Processing…'
                : _status == SpeechResourceStatus.needsDownload
                ? 'Download language & transcribe'
                : widget.retranscribing
                ? 'Transcribe again'
                : 'Transcribe recording',
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }
}

class _DeviceDownload extends StatelessWidget {
  const _DeviceDownload({required this.recording});
  final RecordingViewData recording;
  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final id = recording.reference.fileId;
    if (id == null) return const SizedBox.shrink();
    final file = c.files.where((file) => file.fileId == id).firstOrNull;
    final downloading = c.activeBleDownloadFileId == id;
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        children: [
          FilledButton.icon(
            onPressed: c.connected
                ? (file != null && c.canDownloadOverBle && !downloading
                      ? () => c.downloadFileOverBle(file)
                      : null)
                : () => showScanDevicesSheet(context),
            icon: Icon(
              c.connected ? Icons.download_rounded : Icons.radar_rounded,
            ),
            label: Text(
              !c.connected
                  ? 'Connect device'
                  : downloading
                  ? 'Downloading…'
                  : 'Download recording',
            ),
          ),
          if (downloading) ...[
            const SizedBox(height: 12),
            const LinearProgressIndicator(minHeight: 3),
          ],
        ],
      ),
    );
  }
}

class _ProcessingStatus extends StatelessWidget {
  const _ProcessingStatus({this.progress});
  final SttFileProgress? progress;
  @override
  Widget build(BuildContext context) {
    final stage = progress?.stage;
    final label = switch (stage) {
      SttFileStage.preparing => 'Preparing audio…',
      SttFileStage.uploading => 'Uploading…',
      SttFileStage.queued => 'Waiting to process…',
      SttFileStage.fetching => 'Fetching results…',
      _ => 'Processing…',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: TextStyle(color: AppColors.textSecondary)),
          const SizedBox(height: 8),
          LinearProgressIndicator(value: progress?.fraction, minHeight: 3),
        ],
      ),
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.label,
    required this.initialName,
    required this.maxLength,
    required this.validate,
    this.inputKey,
  });
  final String title;
  final String label;
  final String initialName;
  final int maxLength;
  final String Function(String) validate;
  final Key? inputKey;
  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _input = TextEditingController(text: widget.initialName);
  String? _error;
  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      Navigator.pop(context, widget.validate(_input.text));
    } on ArgumentError catch (error) {
      setState(() => _error = error.message?.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      key: widget.inputKey,
      controller: _input,
      autofocus: true,
      maxLength: widget.maxLength,
      decoration: InputDecoration(
        labelText: widget.label,
        errorText: _error,
        counterText: '',
      ),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Save')),
    ],
  );
}

class _TranslationDialog extends StatefulWidget {
  const _TranslationDialog({
    required this.languages,
    required this.source,
    required this.target,
    this.preparedSource,
    this.preparedTarget,
  });
  final List<SpeechLanguage> languages;
  final String source;
  final String target;
  final String? preparedSource;
  final String? preparedTarget;
  @override
  State<_TranslationDialog> createState() => _TranslationDialogState();
}

class _TranslationDialogState extends State<_TranslationDialog> {
  String? _source;
  String? _target;
  @override
  void initState() {
    super.initState();
    _source = _supported(widget.source);
    _target = _supported(widget.target);
  }

  String? _supported(String? code) {
    if (code == null) return null;
    final normalized = code.toLowerCase();
    final exact = widget.languages
        .where((language) => language.code.toLowerCase() == normalized)
        .firstOrNull;
    if (exact != null) return exact.code;
    // A bare language may suggest a region; explicit scripts/regions must not
    // silently switch to a different dialect or writing system.
    if (normalized.contains('-')) return null;
    final candidates = widget.languages
        .where(
          (language) =>
              language.code.toLowerCase().split('-').first == normalized,
        )
        .toList();
    return candidates.length == 1 ? candidates.single.code : null;
  }

  bool get _needsPreparation =>
      _source != _supported(widget.preparedSource) ||
      _target != _supported(widget.preparedTarget);
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Translate recording text'),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _source,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Source language'),
            items: [
              for (final language in widget.languages)
                DropdownMenuItem(
                  value: language.code,
                  child: Text(language.name, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => setState(() => _source = value),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<String>(
            initialValue: _target,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Target language'),
            items: [
              for (final language in widget.languages)
                DropdownMenuItem(
                  value: language.code,
                  child: Text(language.name, overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: (value) => setState(() => _target = value),
          ),
          const SizedBox(height: 12),
          Text(
            _needsPreparation ? 'Translate on-device after downloading the selected languages.' : 'Translate on-device using the downloaded languages.',
            style: TextStyle(
              fontSize: 13,
              color: AppColors.textSecondary,
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _source != null && _target != null && _source != _target
            ? () => Navigator.pop(context, (
                _source!,
                _target!,
                _needsPreparation,
              ))
            : null,
        child: Text(_needsPreparation ? 'Download & translate' : 'Translate'),
      ),
    ],
  );
}
