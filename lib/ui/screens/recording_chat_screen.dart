import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../ai/chat_service.dart';
import '../../ai/summary_service.dart';
import '../../state/recorder_controller.dart';
import '../../state/recording.dart';
import '../../theme/app_theme.dart';
import '../widgets/formatted_answer.dart';

/// Q&A over one recording. The assistant keeps a working transcript (memory)
/// that it can self-correct via memory edits, and it can re-summarize from the
/// corrected transcript.
class RecordingChatScreen extends StatefulWidget {
  const RecordingChatScreen({super.key, required this.reference});

  final RecordingReference reference;

  @override
  State<RecordingChatScreen> createState() => _RecordingChatScreenState();
}

class _RecordingChatScreenState extends State<RecordingChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  bool _sending = false;

  /// Shown while its answer is on the way.
  String? _pending;

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Why the last question got no answer; stays until the next one is sent.
  String? _error;

  Future<void> _send() async {
    final question = _input.text.trim();
    if (question.isEmpty || _sending) return;
    _input.clear();
    setState(() {
      _sending = true;
      _pending = question;
      _error = null;
    });
    _scrollToEnd();
    try {
      await context
          .read<RecorderController>()
          .sendChatMessage(widget.reference, question);
    } on ChatException catch (e) {
      _restoreQuestion(question);
      _error = e.message;
    } catch (_) {
      _restoreQuestion(question);
      _error = 'Chat failed. Please try again.';
    } finally {
      if (mounted) {
        setState(() {
          _sending = false;
          _pending = null;
        });
      }
    }
    _scrollToEnd();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  /// Puts an unanswered question back so it need not be typed again.
  void _restoreQuestion(String question) {
    if (mounted && _input.text.isEmpty) _input.text = question;
  }

  Future<void> _confirmClear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear this chat?'),
        content: const Text('The questions and answers will be deleted.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      context.read<RecorderController>().clearChatHistory(widget.reference);
    }
  }

  Future<void> _resummarize() async {
    final template = await showModalBottomSheet<SummaryTemplate>(
      context: context,
      useSafeArea: true,
      builder: (_) => const _ChatTemplateSheet(),
    );
    if (template == null || !mounted) return;
    try {
      await context
          .read<RecorderController>()
          .summarizeFromChatTranscript(widget.reference, template: template);
      if (mounted) _notice('Summary regenerated from the corrected transcript.');
    } on Exception catch (e) {
      _notice('$e');
    }
  }

  void _notice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final history = c.chatHistoryFor(widget.reference);
    final messages = [
      ...history,
      if (_pending != null) ChatMessage(role: 'user', content: _pending!),
    ];
    final busy = c.isChatBusy(widget.reference) || _sending;
    final hasEdits = c.hasChatMemoryEdits(widget.reference);

    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        title: const Text('Ask about this recording'),
        actions: [
          if (hasEdits)
            IconButton(
              tooltip: 'Re-summarize from corrected transcript',
              onPressed: busy ? null : _resummarize,
              icon: const Icon(Icons.auto_awesome_rounded),
            ),
          if (hasEdits)
            IconButton(
              tooltip: 'Reset memory',
              onPressed: () => c.resetChatMemory(widget.reference),
              icon: const Icon(Icons.restore_rounded),
            ),
          if (history.isNotEmpty)
            IconButton(
              tooltip: 'Clear chat',
              onPressed: busy ? null : _confirmClear,
              icon: const Icon(Icons.delete_outline_rounded),
            ),
        ],
      ),
      body: Column(
        children: [
          if (hasEdits)
            Container(
              width: double.infinity,
              color: AppColors.amber.withValues(alpha: 0.12),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Text(
                'Memory edited — answers and summary now use the corrected transcript.',
                style: TextStyle(fontSize: 12, color: AppColors.amber),
              ),
            ),
          Expanded(
            child: messages.isEmpty
                ? Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'Ask a question about this recording. You can also point out typos and the assistant will correct its memory.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 15 * c.transcriptScale,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    itemCount: messages.length,
                    itemBuilder: (context, i) =>
                        _ChatBubble(
                          message: messages[i],
                          textScale: c.transcriptScale,
                        ),
                  ),
          ),
          if (busy) const LinearProgressIndicator(minHeight: 2),
          if (_error != null && !busy)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: Row(
                children: [
                  Icon(
                    Icons.error_outline_rounded,
                    size: 20,
                    color: AppColors.coral,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(color: AppColors.coral, fontSize: 14),
                    ),
                  ),
                ],
              ),
            ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      style: TextStyle(fontSize: 15 * c.transcriptScale),
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(
                        hintText: 'Ask a question…',
                        hintStyle: TextStyle(
                          fontSize: 15 * c.transcriptScale,
                          color: AppColors.textSecondary,
                        ),
                        fillColor: AppColors.bgCard,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 14,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(26),
                          borderSide: BorderSide.none,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(26),
                          borderSide: BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(26),
                          borderSide: BorderSide(
                            color: AppColors.accent,
                            width: 1.6,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: AppColors.ink,
                      foregroundColor: AppColors.onInk,
                      fixedSize: const Size.square(50),
                    ),
                    onPressed: busy ? null : _send,
                    icon: _sending
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.arrow_upward_rounded),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({required this.message, required this.textScale});

  final ChatMessage message;

  /// The font size chosen in Settings, as in the transcript.
  final double textScale;

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == 'user';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
        constraints: const BoxConstraints(maxWidth: 420),
        decoration: BoxDecoration(
          color: isUser ? AppColors.ink : AppColors.bgCard,
          borderRadius: BorderRadius.circular(22),
        ),
        child: SelectionArea(
          child: isUser
              ? Text(
                  message.content,
                  style: TextStyle(
                    color: AppColors.onInk,
                    fontSize: 15 * textScale,
                    height: 1.5,
                  ),
                )
              : FormattedAnswer(message.content, fontSize: 15 * textScale),
        ),
      ),
    );
  }
}

class _ChatTemplateSheet extends StatelessWidget {
  const _ChatTemplateSheet();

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
              'Re-summarize with…',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            for (final template in SummaryTemplate.values)
              ListTile(
                leading: Icon(
                  _chatTemplateIcon(template),
                  color: AppColors.accent,
                ),
                title: Text(_chatTemplateLabel(template)),
                onTap: () => Navigator.pop(context, template),
              ),
          ],
        ),
      ),
    );
  }
}

String _chatTemplateLabel(SummaryTemplate template) => switch (template) {
  SummaryTemplate.meeting => 'Meeting',
  SummaryTemplate.lecture => 'Lecture',
  SummaryTemplate.interview => 'Interview',
  SummaryTemplate.general => 'General',
};

IconData _chatTemplateIcon(SummaryTemplate template) => switch (template) {
  SummaryTemplate.meeting => Icons.groups_rounded,
  SummaryTemplate.lecture => Icons.school_rounded,
  SummaryTemplate.interview => Icons.forum_rounded,
  SummaryTemplate.general => Icons.notes_rounded,
};
