import '../ai/summary_service.dart';
import '../state/action_inbox.dart';
import '../ui/action_format.dart';

/// What the receiving app is asked to do with a recording.
enum HandoffRequest {
  followUp(
    'Draft a follow-up message',
    'Draft a short follow-up message I can send to the people in this '
        'recording. Cover what was agreed and who does what by when. Write it '
        'in the language of the recording.',
  ),
  plan(
    'Plan my next steps',
    'Turn this recording into a practical plan for me: what to do first, what '
        'can wait, what to prepare, and what is still unclear.',
  ),
  explain(
    'Explain it simply',
    'Explain this recording in simple words. Say what matters, why it '
        'matters, and explain any term I may not know.',
  ),
  notes('Just send the notes', null);

  const HandoffRequest(this.label, this.prompt);

  final String label;
  final String? prompt;
}

/// Android refuses to pass roughly 1 MB between apps, at two bytes per
/// character. Longer recordings go through the share sheet as a file.
const int maxDirectShareChars = 200000;

/// Plain text that makes sense to an assistant that has never seen the app.
String buildHandoffText({
  required HandoffRequest request,
  required String title,
  DateTime? recordedAt,
  RecordingSummary? summary,
  List<ActionItem> actions = const [],
  String? transcript,
}) {
  final prompt = request.prompt;
  return [
    if (prompt != null)
      '$prompt\n\nThe notes come from a voice recording, so some words may be '
          'misheard. Do not make up anything that is not in them.',
    [
      'Recording: $title',
      if (recordedAt != null) 'Recorded: ${formatDay(recordedAt, year: true)}',
    ].join('\n'),
    if (summary != null) 'SUMMARY\n${summaryToPlainText(summary)}',
    if (actions.isNotEmpty)
      [
        'TO-DOS',
        for (final item in actions)
          [
            '- ${item.title}',
            if (item.owner != null) ' (${item.owner})',
            if (item.due != null)
              ', due ${formatDue(item.due!, hasTime: item.hasTime, year: true)}',
            if (item.status == ActionStatus.done) ' [done]',
          ].join(),
      ].join('\n'),
    if (transcript != null && transcript.trim().isNotEmpty)
      'TRANSCRIPT\n${transcript.trim()}',
  ].join('\n\n');
}
