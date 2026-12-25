import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../state/action_inbox.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/action_card.dart';
import '../widgets/widgets.dart';

/// Everything to do from all recordings, new finds first.
class ActionsScreen extends StatelessWidget {
  const ActionsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final inbox = c.actionInbox;
    final suggested = inbox.withStatus(ActionStatus.suggested);
    final open = inbox.withStatus(ActionStatus.open)
      ..sort((a, b) {
        final (left, right) = (a.due, b.due);
        if (left == null || right == null) {
          return left == right ? 0 : (left == null ? 1 : -1);
        }
        return left.compareTo(right);
      });
    final done = inbox.withStatus(ActionStatus.done);
    final older = c.unscannedRecordings.length;
    final scansLeft = inbox.scansLeft;
    final error = inbox.lastError;
    final muted = TextStyle(color: AppColors.textSecondary, height: 1.4);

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
            Row(
              children: [
                const Expanded(child: PageTitle('To-do')),
                TextButton.icon(
                  onPressed: () => chooseCalendar(context),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.calendar_month_rounded, size: 18),
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 130),
                    child: Text(
                      inbox.calendarName ?? 'Choose calendar',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (inbox.isBusy)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        scansLeft == 1
                            ? 'Looking for to-dos in 1 recording…'
                            : 'Looking for to-dos in $scansLeft recordings…',
                        style: muted,
                      ),
                    ),
                  ],
                ),
              )
            else if (error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  error,
                  style: TextStyle(color: AppColors.coral, height: 1.4),
                ),
              ),
            if (suggested.isEmpty && open.isEmpty && done.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  c.autoActions
                      ? 'Nothing to do yet. When a recording is transcribed, '
                            'tasks and appointments from it show up here.'
                      : 'Finding to-dos automatically is off in Settings. You '
                            'can still look for them in a recording’s '
                            'AI Summary tab.',
                  style: muted,
                ),
              ),
            if (suggested.isNotEmpty) ...[
              SectionLabel('Found in your recordings (${suggested.length})'),
              for (final item in suggested)
                ActionCard(key: ValueKey(item.id), item: item),
              const SizedBox(height: 8),
            ],
            if (open.isNotEmpty) ...[
              SectionLabel('To do (${open.length})'),
              for (final item in open)
                ActionCard(key: ValueKey(item.id), item: item),
              const SizedBox(height: 8),
            ],
            if (done.isNotEmpty)
              ExpansionTile(
                key: const ValueKey('done-actions'),
                tilePadding: EdgeInsets.zero,
                shape: const Border(),
                title: Text('Done (${done.length})', style: muted),
                children: [
                  for (final item in done.reversed)
                    ActionCard(key: ValueKey(item.id), item: item),
                ],
              ),
            if (older > 0 && !inbox.isBusy) ...[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('scan-older'),
                onPressed: c.scanOlderRecordings,
                icon: const Icon(Icons.auto_awesome_rounded, size: 18),
                label: Text(
                  older == 1
                      ? 'Check 1 recording not looked at yet'
                      : 'Check $older recordings not looked at yet',
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Sends their transcripts to ${c.aiConfig.provider.label}.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
