import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import 'widgets.dart';

/// Live / final transcript card.
///
/// Use [compact] on the live home view to avoid duplicating large chrome.
class TranscriptPanel extends StatelessWidget {
  const TranscriptPanel({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final hasText =
        c.transcript.isNotEmpty || (c.transcriptPartial?.isNotEmpty ?? false);
    final show =
        c.autoTranscribe ||
        c.transcribing ||
        hasText ||
        c.transcriptError != null ||
        !c.sttConfigured;

    if (!show) return const SizedBox.shrink();

    final draft = c.transcript.isNotEmpty
        ? c.transcript
        : (c.transcriptPartial ?? '');

    if (compact) {
      if (!hasText && c.sttConfigured) return const SizedBox.shrink();
      return SurfaceCard(
        borderColor: AppColors.violet.withValues(alpha: 0.25),
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!c.sttConfigured)
              Text(
                'Set up a speech service in Settings',
                style: TextStyle(color: AppColors.amber, fontSize: 12),
              )
            else if (hasText)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Transcript',
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: draft));
                      ScaffoldMessenger.of(
                        context,
                      ).showSnackBar(const SnackBar(content: Text('Transcript copied')));
                    },
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('Copy'),
                  ),
                ],
              ),
          ],
        ),
      );
    }

    return SurfaceCard(
      borderColor: AppColors.violet.withValues(alpha: 0.35),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                Icons.subtitles_outlined,
                color: AppColors.violet,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  c.streamingSttActive
                      ? 'Live transcription'
                      : c.transcribing
                      ? 'Transcribing…'
                      : 'Transcript',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ),
              if (c.streamingSttActive || c.transcribing)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.violet,
                  ),
                ),
              const SizedBox(width: 6),
              Switch.adaptive(
                value: c.autoTranscribe,
                activeTrackColor: AppColors.violet.withValues(alpha: 0.45),
                activeThumbColor: AppColors.violet,
                onChanged: c.setAutoTranscribe,
              ),
            ],
          ),
          if (!c.sttConfigured) ...[
            const SizedBox(height: 8),
            Text(
              'Set up a speech service in Settings',
              style: TextStyle(
                color: AppColors.amber,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ],
          if (c.transcriptError != null) ...[
            const SizedBox(height: 8),
            Text(
              c.transcriptError!,
              style: TextStyle(
                color: AppColors.coral,
                fontSize: 11,
                height: 1.35,
              ),
            ),
          ],
          if (draft.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              constraints: const BoxConstraints(maxHeight: 160),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.bgElevated,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.border),
              ),
              child: _LiveTranscriptList(text: draft),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton.icon(
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: draft));
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(const SnackBar(content: Text('Transcript copied')));
                  },
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('Copy'),
                ),
                TextButton(
                  onPressed: c.clearTranscript,
                  child: const Text('Clear'),
                ),
              ],
            ),
          ] else if (c.sttConfigured && c.autoTranscribe) ...[
            const SizedBox(height: 8),
            Text(
              c.streamingSttActive
                  ? 'Transcribing…'
                  : c.speechProvider == SttProvider.moss
                  ? 'Text is generated after recording ends'
                  : 'Waiting for speech',
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Renders the live transcript as a scrollable list of visible lines instead of
/// one large Text widget, and only auto-scrolls while already at the bottom.
class _LiveTranscriptList extends StatefulWidget {
  const _LiveTranscriptList({required this.text});

  final String text;

  @override
  State<_LiveTranscriptList> createState() => _LiveTranscriptListState();
}

class _LiveTranscriptListState extends State<_LiveTranscriptList> {
  final _scroll = ScrollController();
  late List<String> _lines;

  @override
  void initState() {
    super.initState();
    _lines = _split(widget.text);
  }

  static List<String> _split(String text) {
    final lines = <String>[];
    for (final line in text.split('\n')) {
      if (line.trim().isNotEmpty) lines.add(line);
    }
    return lines.isEmpty ? [''] : lines;
  }

  bool get _atBottom {
    if (!_scroll.hasClients) return true;
    final position = _scroll.position;
    return position.maxScrollExtent - position.pixels < 96;
  }

  @override
  void didUpdateWidget(_LiveTranscriptList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      final wasAtBottom = _atBottom;
      _lines = _split(widget.text);
      if (wasAtBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scale = context.watch<RecorderController>().transcriptScale;
    return ListView.builder(
      controller: _scroll,
      itemCount: _lines.length,
      itemBuilder: (context, index) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(
          _lines[index],
          style: TextStyle(
            fontSize: (18 * scale).roundToDouble(),
            height: 1.5,
            color: AppColors.textPrimary,
          ),
        ),
      ),
    );
  }
}
