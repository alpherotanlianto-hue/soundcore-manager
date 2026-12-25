import 'package:device_calendar/device_calendar.dart' show Calendar;
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../../export/calendar_service.dart';
import '../../state/action_inbox.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../action_format.dart';
import '../recording_navigation.dart';
import 'widgets.dart';

void _notice(BuildContext context, String message, {SnackBarAction? action}) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        action: action,
        // Snack bars with an action otherwise stay until dismissed.
        persist: false,
      ),
    );
}

/// Asks for calendar access and lets the user pick where events go. The
/// choice is remembered. False when the user backed out.
Future<bool> chooseCalendar(BuildContext context) async {
  final inbox = context.read<RecorderController>().actionInbox;
  final List<Calendar> calendars;
  try {
    if (!await inbox.calendar.requestAccess()) {
      if (context.mounted) {
        _notice(
          context,
          'Allow calendar access to add events.',
          action: const SnackBarAction(
            label: 'Settings',
            onPressed: openAppSettings,
          ),
        );
      }
      return false;
    }
    calendars = await inbox.calendar.writableCalendars();
  } catch (_) {
    if (context.mounted) _notice(context, 'Could not open your calendars.');
    return false;
  }
  if (!context.mounted) return false;
  if (calendars.isEmpty) {
    _notice(context, 'No calendar on this phone accepts new events.');
    return false;
  }
  final chosen = await showModalBottomSheet<Calendar>(
    context: context,
    // Above the shell, whose messages would cover the buttons.
    useRootNavigator: true,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: AppColors.bgCard,
    builder: (sheet) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheet).height * .7,
        ),
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                'Which calendar should to-dos go in?',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
              subtitle: Text('You can change this later in the To-do tab.'),
            ),
            for (final calendar in calendars)
              ListTile(
                leading: Icon(
                  Icons.circle,
                  color: calendar.color == null
                      ? AppColors.accent
                      : Color(calendar.color!).withAlpha(255),
                ),
                title: Text(calendar.name ?? 'Calendar'),
                subtitle:
                    calendar.accountName == null ||
                        calendar.accountName == calendar.name
                    ? null
                    : Text(calendar.accountName!),
                trailing: calendar.id == inbox.calendarId
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(sheet, calendar),
              ),
          ],
        ),
      ),
    ),
  );
  if (chosen == null) return false;
  await inbox.chooseCalendar(chosen.id!, chosen.name ?? 'Calendar');
  return true;
}

/// Saves [item] to the list and, if asked, the calendar, and says what
/// happened.
Future<void> acceptAction(
  BuildContext context,
  ActionItem item, {
  required bool toCalendar,
}) async {
  final inbox = context.read<RecorderController>().actionInbox;
  if (toCalendar && item.calendarId == null && inbox.calendarId == null) {
    if (!await chooseCalendar(context) || !context.mounted) return;
  }
  try {
    await inbox.accept(item, toCalendar: toCalendar);
  } on CalendarException catch (error) {
    if (context.mounted) _notice(context, error.message);
    return;
  } catch (_) {
    if (context.mounted) _notice(context, 'Could not save this to-do.');
    return;
  }
  if (!context.mounted) return;
  _notice(context, switch (toCalendar) {
    true when item.inCalendar => 'Calendar event updated',
    true => 'Added to ${inbox.calendarName ?? 'your calendar'}',
    false when item.status == ActionStatus.suggested =>
      'Added to your to-do list',
    false => 'Saved',
  });
}

/// Hides an item for good; scanning its recording again does not bring it back.
void _dismiss(BuildContext context, ActionItem item, String message) {
  final inbox = context.read<RecorderController>().actionInbox;
  inbox.setStatus(item.id, ActionStatus.skipped);
  _notice(
    context,
    message,
    action: SnackBarAction(
      label: 'Undo',
      onPressed: () => inbox.setStatus(item.id, item.status),
    ),
  );
}

Future<void> editAction(BuildContext context, ActionItem item) async {
  final result = await showModalBottomSheet<(ActionItem, bool)>(
    context: context,
    // Above the shell, whose messages would cover the buttons.
    useRootNavigator: true,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: AppColors.bgCard,
    builder: (_) => _EditSheet(item: item),
  );
  if (result == null || !context.mounted) return;
  if (result.$1.status == ActionStatus.skipped) {
    _dismiss(
      context,
      item,
      item.inCalendar ? 'Deleted here. The calendar event stays.' : 'Deleted',
    );
    return;
  }
  await acceptAction(context, result.$1, toCalendar: result.$2);
}

class _EditSheet extends StatefulWidget {
  const _EditSheet({required this.item});

  final ActionItem item;

  @override
  State<_EditSheet> createState() => _EditSheetState();
}

class _EditSheetState extends State<_EditSheet> {
  late final _title = TextEditingController(text: widget.item.title);
  late DateTime? _due = widget.item.due;
  late bool _hasTime = widget.item.hasTime;
  late bool _toCalendar =
      widget.item.inCalendar ||
      widget.item.status == ActionStatus.suggested &&
          !widget.item.isPast(DateTime.now());

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final initial = _due ?? now;
    final first = DateTime(now.year - 1);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isBefore(first) ? now : initial,
      firstDate: first,
      lastDate: DateTime(now.year + 10, 12, 31),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _due = _hasTime
          ? DateTime(
              picked.year,
              picked.month,
              picked.day,
              _due!.hour,
              _due!.minute,
            )
          : picked;
    });
  }

  Future<void> _pickTime() async {
    final due = _due!;
    final picked = await showTimePicker(
      context: context,
      initialTime: _hasTime
          ? TimeOfDay.fromDateTime(due)
          : const TimeOfDay(hour: 9, minute: 0),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _hasTime = true;
      _due = DateTime(due.year, due.month, due.day, picked.hour, picked.minute);
    });
  }

  void _save() {
    final title = _title.text.trim();
    if (title.isEmpty) return;
    Navigator.pop(context, (
      widget.item.copyWith(title: title, due: () => _due, hasTime: _hasTime),
      _toCalendar && _due != null,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final due = _due;
    final inCalendar = widget.item.inCalendar;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        0,
        20,
        16 + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                key: const ValueKey('action-title'),
                controller: _title,
                minLines: 1,
                maxLines: 3,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(labelText: 'To-do'),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.event_rounded),
                title: Text(due == null ? 'Add a date' : formatDay(due)),
                onTap: _pickDate,
                // The calendar event would keep the old date.
                trailing: due == null || inCalendar
                    ? null
                    : IconButton(
                        tooltip: 'Remove date',
                        onPressed: () => setState(() {
                          _due = null;
                          _hasTime = false;
                        }),
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
              if (due != null)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.schedule_rounded),
                  title: Text(_hasTime ? formatTime(due) : 'All day'),
                  onTap: _pickTime,
                  trailing: _hasTime
                      ? IconButton(
                          tooltip: 'Remove time',
                          onPressed: () => setState(() {
                            _hasTime = false;
                            _due = DateTime(due.year, due.month, due.day);
                          }),
                          icon: const Icon(Icons.close_rounded),
                        )
                      : null,
                ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  inCalendar ? 'Update the calendar event' : 'Add to calendar',
                ),
                subtitle: Text(
                  due == null
                      ? 'Needs a date'
                      : _hasTime
                      ? 'Reminder 30 minutes before'
                      : 'Reminder at 9:00 AM the day before',
                ),
                value: due != null && _toCalendar,
                // Turning it off would leave the event out of step.
                onChanged: due == null || inCalendar
                    ? null
                    : (value) => setState(() => _toCalendar = value),
              ),
              const SizedBox(height: 8),
              FilledButton(
                key: const ValueKey('save-action'),
                onPressed: _title.text.trim().isEmpty ? null : _save,
                child: const Text('Save'),
              ),
              if (widget.item.status != ActionStatus.suggested)
                TextButton(
                  key: const ValueKey('delete-action'),
                  onPressed: () => Navigator.pop(context, (
                    widget.item.copyWith(status: ActionStatus.skipped),
                    false,
                  )),
                  child: Text(
                    'Delete to-do',
                    style: TextStyle(color: AppColors.coral),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One found or accepted to-do.
class ActionCard extends StatelessWidget {
  const ActionCard({super.key, required this.item, this.showSource = true});

  final ActionItem item;

  /// Links to the recording; off when already shown inside it.
  final bool showSource;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final inbox = c.actionInbox;
    final due = item.due;
    final past = item.isPast(DateTime.now());
    final suggested = item.status == ActionStatus.suggested;
    final done = item.status == ActionStatus.done;
    final secondary = TextStyle(fontSize: 13, color: AppColors.textSecondary);
    final toCalendar = due != null && !past;

    final details = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          item.title,
          style: TextStyle(
            fontSize: 16,
            height: 1.3,
            fontWeight: FontWeight.w600,
            color: done ? AppColors.textMuted : null,
            decoration: done ? TextDecoration.lineThrough : null,
          ),
        ),
        const SizedBox(height: 4),
        if (due != null)
          Text(
            [
              formatDue(due, hasTime: item.hasTime),
              if (past && !done) suggested ? 'already passed' : 'overdue',
              if (item.inCalendar) 'in calendar',
            ].join(' · '),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: past && !done ? AppColors.coral : AppColors.accent,
            ),
          )
        else if (suggested)
          Text(
            item.whenSaid == null ? 'No date' : 'No exact date',
            style: secondary,
          ),
        if (item.owner != null) Text('Who: ${item.owner}', style: secondary),
        if (suggested) ...[
          if (item.whenSaid != null)
            Text('They said: “${item.whenSaid}”', style: secondary),
          const SizedBox(height: 4),
          Text(
            '“${item.evidence}”',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              color: AppColors.textMuted,
            ),
          ),
        ],
        if (showSource)
          InkWell(
            onTap: () => RecordingNavigation.open(
              context,
              c.referenceForKey(item.recordingKey),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                'From ${c.recordingView(c.referenceForKey(item.recordingKey)).title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, color: AppColors.textMuted),
              ),
            ),
          ),
        if (suggested)
          Wrap(
            spacing: 8,
            children: [
              FilledButton.icon(
                key: ValueKey('add-${item.id}'),
                onPressed: () =>
                    acceptAction(context, item, toCalendar: toCalendar),
                icon: Icon(
                  toCalendar
                      ? Icons.event_available_rounded
                      : Icons.playlist_add_check_rounded,
                  size: 18,
                ),
                label: Text(toCalendar ? 'Add to calendar' : 'Add to list'),
              ),
              TextButton(
                onPressed: () => editAction(context, item),
                child: const Text('Edit'),
              ),
              TextButton(
                onPressed: () => _dismiss(context, item, 'Skipped'),
                child: const Text('Skip'),
              ),
            ],
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: SurfaceCard(
        padding: EdgeInsets.fromLTRB(suggested ? 18 : 6, 14, 16, 12),
        onTap: suggested ? null : () => editAction(context, item),
        child: suggested
            ? SizedBox(width: double.infinity, child: details)
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Checkbox(
                    value: done,
                    semanticLabel: 'Done: ${item.title}',
                    onChanged: (value) => inbox.setStatus(
                      item.id,
                      value == true ? ActionStatus.done : ActionStatus.open,
                    ),
                  ),
                  Expanded(child: details),
                ],
              ),
      ),
    );
  }
}
