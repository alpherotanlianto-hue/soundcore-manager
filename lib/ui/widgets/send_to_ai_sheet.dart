import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../ai/stt_types.dart';
import '../../ai/transcript_segment.dart';
import '../../export/ai_handoff.dart';
import '../../platform/actions_platform.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';

/// Sends a recording's notes, with a ready-made request, to another app.
Future<void> showSendToAiSheet(
  BuildContext context,
  RecordingReference reference,
) => showModalBottomSheet<void>(
  context: context,
  useRootNavigator: true,
  useSafeArea: true,
  isScrollControlled: true,
  showDragHandle: true,
  backgroundColor: AppColors.bgCard,
  builder: (_) => _SendToAiSheet(reference: reference),
);

class _SendToAiSheet extends StatefulWidget {
  const _SendToAiSheet({required this.reference});

  final RecordingReference reference;

  @override
  State<_SendToAiSheet> createState() => _SendToAiSheetState();
}

class _SendToAiSheetState extends State<_SendToAiSheet> {
  final _targets = ActionsPlatform.instance.shareTargets();
  HandoffRequest _request = HandoffRequest.followUp;
  bool _transcript = true;
  String? _error;

  String _text({required bool transcript}) {
    final c = context.read<RecorderController>();
    final recording = c.recordingView(widget.reference);
    return buildHandoffText(
      request: _request,
      title: recording.title,
      recordedAt: recording.recordedAt,
      summary: recording.summary,
      actions: c.actionInbox.forRecording(c.actionKey(widget.reference)),
      transcript: !transcript
          ? null
          : recording.segments.isEmpty
          ? normalizeSttText(recording.text)
          : [
              for (final s in recording.segments)
                s.speaker.isEmpty
                    ? s.text
                    : '${speakerLabel(s.speaker, recording.speakerNames)}: '
                          '${s.text}',
            ].join('\n'),
    );
  }

  Future<void> _send(ShareTarget target) async {
    final text = _text(transcript: _transcript);
    if (text.length > maxDirectShareChars) {
      setState(
        () => _error =
            'This recording is too long to send to ${target.name} directly. '
            'Use “Other apps”, which sends it as a file, or turn off the full '
            'transcript.',
      );
      return;
    }
    final sent = await ActionsPlatform.instance.sendText(target.package, text);
    if (!mounted) return;
    if (sent) {
      Navigator.pop(context);
    } else {
      setState(() => _error = 'Could not open ${target.name}.');
    }
  }

  Future<void> _sendElsewhere() async {
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    final text = _text(transcript: _transcript);
    try {
      if (text.length > maxDirectShareChars) {
        final directory = await getTemporaryDirectory();
        final file = File('${directory.path}/recording-notes.txt');
        await file.writeAsString(text, flush: true);
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(file.path, mimeType: 'text/plain')],
            sharePositionOrigin: origin,
          ),
        );
      } else {
        await SharePlus.instance.share(
          ShareParams(text: text, sharePositionOrigin: origin),
        );
      }
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not share. Please try again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final recording = context.watch<RecorderController>().recordingView(
      widget.reference,
    );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Send to an AI app',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            const Text('What should it do?'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final request in HandoffRequest.values)
                  ChoiceChip(
                    label: Text(request.label),
                    selected: _request == request,
                    onSelected: (_) => setState(() => _request = request),
                  ),
              ],
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Include the full transcript'),
              subtitle: recording.summary == null
                  ? const Text('There is no summary yet, so keep this on')
                  : null,
              value: _transcript,
              onChanged: (value) => setState(() {
                _transcript = value;
                _error = null;
              }),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _error!,
                  style: TextStyle(color: AppColors.coral, height: 1.4),
                ),
              ),
            FutureBuilder(
              future: _targets,
              builder: (context, snapshot) => Column(
                children: [
                  for (final target in snapshot.data ?? const <ShareTarget>[])
                    ListTile(
                      key: ValueKey('send-${target.package}'),
                      contentPadding: EdgeInsets.zero,
                      leading: target.icon == null
                          ? const Icon(Icons.auto_awesome_rounded)
                          : Image.memory(target.icon!, width: 36, height: 36),
                      title: Text(target.name),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _send(target),
                    ),
                ],
              ),
            ),
            ListTile(
              key: const ValueKey('send-other'),
              contentPadding: EdgeInsets.zero,
              leading: const SizedBox(
                width: 36,
                child: Icon(Icons.ios_share_rounded),
              ),
              title: const Text('Other apps'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: _sendElsewhere,
            ),
          ],
        ),
      ),
    );
  }
}
