import 'dart:io';

import 'package:device_calendar/device_calendar.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../ai/summary_service.dart';
import '../theme/app_theme.dart';

/// One calendar-ready action item with a resolved date.
class CalendarEventSpec {
  const CalendarEventSpec({
    required this.task,
    required this.evidence,
    required this.date,
    this.owner,
  });

  final String task;
  final String evidence;
  final DateTime date;
  final String? owner;
}

/// Parses a free-form AI due date ("2026-12-20", "2026/12/20", "Dec 20 2026",
/// ISO timestamps…) into a calendar date, or null when it cannot be parsed.
DateTime? parseDueDate(String? raw) {
  if (raw == null) return null;
  final s = raw.trim();
  if (s.isEmpty) return null;
  final match = RegExp(
    r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})(?:[ T](\d{1,2}):(\d{2}))?$',
  ).firstMatch(s);
  if (match != null) {
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    if (month >= 1 && month <= 12 && day >= 1 && day <= 31) {
      return DateTime(year, month, day);
    }
  }
  final dt = DateTime.tryParse(s);
  if (dt != null) return DateTime(dt.year, dt.month, dt.day);
  return null;
}

String _two(int v) => v.toString().padLeft(2, '0');
String _dateOnly(DateTime d) => '${d.year}${_two(d.month)}${_two(d.day)}';

String _icsEscape(String s) => s
    .replaceAll(r'\', r'\\')
    .replaceAll(';', r'\;')
    .replaceAll(',', r'\,')
    .replaceAll('\r\n', r'\n')
    .replaceAll('\n', r'\n');

/// Generates a standard iCalendar (.ics) payload — one all-day VEVENT per
/// action, title = task, date = due date, description = owner + evidence.
String buildIcsContent(List<CalendarEventSpec> specs) {
  final now = DateTime.now().toUtc();
  final dtstamp = '${now.year}${_two(now.month)}${_two(now.day)}'
      'T${_two(now.hour)}${_two(now.minute)}${_two(now.second)}Z';
  final buffer = StringBuffer()
    ..writeln('BEGIN:VCALENDAR')
    ..writeln('VERSION:2.0')
    ..writeln('PRODID:-//Soundcore Manager//EN')
    ..writeln('CALSCALE:GREGORIAN');
  for (var i = 0; i < specs.length; i++) {
    final spec = specs[i];
    final description = [
      if (spec.owner != null) 'Owner: ${spec.owner}',
      'Evidence: "${spec.evidence}"',
    ].join('\n');
    buffer
      ..writeln('BEGIN:VEVENT')
      ..writeln('UID:${now.microsecondsSinceEpoch}-$i@soundcore')
      ..writeln('DTSTAMP:$dtstamp')
      ..writeln('DTSTART;VALUE=DATE:${_dateOnly(spec.date)}')
      ..writeln('SUMMARY:${_icsEscape(spec.task)}')
      ..writeln('DESCRIPTION:${_icsEscape(description)}')
      ..writeln('END:VEVENT');
  }
  buffer.writeln('END:VCALENDAR');
  return buffer.toString();
}

/// Writes the .ics to a temp file and opens the share sheet so the user can
/// open it in Google Calendar, Samsung Calendar or any other calendar app.
Future<void> shareCalendarIcs(
  BuildContext context,
  List<CalendarEventSpec> specs,
) async {
  // Capture the share origin before any async gap.
  final box = context.findRenderObject() as RenderBox?;
  final origin = box == null
      ? null
      : box.localToGlobal(Offset.zero) & box.size;

  final dir = await getTemporaryDirectory();
  final file = File(
    '${dir.path}${Platform.pathSeparator}'
    'soundcore_actions_${DateTime.now().millisecondsSinceEpoch}.ics',
  );
  await file.writeAsString(buildIcsContent(specs), flush: true);

  await SharePlus.instance.share(
    ShareParams(
      files: [XFile(file.path, mimeType: 'text/calendar')],
      title: 'Action items',
      subject: 'Calendar action items',
      sharePositionOrigin: origin,
    ),
  );
}

Future<bool> _requestCalendarPermission() async {
  final plugin = DeviceCalendarPlugin();
  final result = await plugin.requestPermissions();
  return result.data ?? false;
}

Future<Result<String>?> _createCalendarEvent(
  Calendar calendar,
  CalendarEventSpec spec,
) async {
  final plugin = DeviceCalendarPlugin();
  final start = TZDateTime(
    local,
    spec.date.year,
    spec.date.month,
    spec.date.day,
  );
  final description = [
    if (spec.owner != null) 'Owner: ${spec.owner}',
    'Evidence: "${spec.evidence}"',
  ].join('\n');
  final event = Event(
    calendar.id,
    title: spec.task,
    start: start,
    // The last day; the plugin adds the closing midnight itself.
    end: start,
    description: description,
    allDay: true,
  );
  return plugin.createOrUpdateEvent(event);
}

void _noticeNeedsDate(BuildContext context, int count) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        count == 1
            ? 'One item was skipped because it has no due date.'
            : '$count items were skipped because they have no due date.',
      ),
    ),
  );
}

/// Full "add to calendar" flow for one or more actions. Undated items prompt
/// for a date (default: tomorrow); cancelling that prompt skips them. The user
/// then chooses, per invocation, between the device calendar and a shared .ics.
Future<void> addActionsToCalendar(
  BuildContext context,
  List<SummaryAction> actions,
) async {
  if (actions.isEmpty) return;

  final specs = <CalendarEventSpec>[];
  final undated = <SummaryAction>[];
  for (final action in actions) {
    final date = parseDueDate(action.dueDate);
    if (date != null) {
      specs.add(
        CalendarEventSpec(
          task: action.task,
          evidence: action.evidence,
          owner: action.owner,
          date: date,
        ),
      );
    } else {
      undated.add(action);
    }
  }

  var skippedUndated = false;
  if (undated.isNotEmpty) {
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    final picked = await showDatePicker(
      context: context,
      initialDate: tomorrow,
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365 * 5)),
      helpText: actions.length == 1
          ? 'Pick a due date for this item'
          : 'Pick a due date for the items without one',
    );
    if (picked == null) {
      skippedUndated = true;
    } else {
      for (final action in undated) {
        specs.add(
          CalendarEventSpec(
            task: action.task,
            evidence: action.evidence,
            owner: action.owner,
            date: picked,
          ),
        );
      }
    }
  }

  if (specs.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('This item needs a due date.')),
      );
    }
    return;
  }

  if (!context.mounted) return;
  final choice = await showModalBottomSheet<String>(
    context: context,
    useSafeArea: true,
    backgroundColor: AppColors.bgCard,
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text(
              'Add to calendar',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.calendar_month_rounded),
            title: const Text('Device calendar'),
            subtitle: const Text('Choose a calendar on this device'),
            onTap: () => Navigator.pop(sheetContext, 'device'),
          ),
          ListTile(
            leading: const Icon(Icons.ios_share_rounded),
            title: const Text('Calendar file (.ics)'),
            subtitle: const Text('Open in Google Calendar, Samsung Calendar…'),
            onTap: () => Navigator.pop(sheetContext, 'ics'),
          ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return;

  if (choice == 'ics') {
    await shareCalendarIcs(context, specs);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Shared ${specs.length} action item${specs.length == 1 ? '' : 's'} as a calendar file.',
          ),
        ),
      );
    }
    if (skippedUndated && context.mounted) {
      _noticeNeedsDate(context, undated.length);
    }
    return;
  }

  await _addToDeviceCalendar(context, specs, undated.length, skippedUndated);
}

Future<void> _addToDeviceCalendar(
  BuildContext context,
  List<CalendarEventSpec> specs,
  int undatedCount,
  bool skippedUndated,
) async {
  // Device calendar path.
  final granted = await _requestCalendarPermission();
  if (!granted) {
    if (!context.mounted) return;
    final useIcs = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Calendar permission denied'),
        content: const Text(
          'Soundcore needs calendar access to add events. You can instead '
          'share a .ics file and open it in any calendar app.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Use .ics file'),
          ),
        ],
      ),
    );
    if (useIcs == true && context.mounted) {
      await shareCalendarIcs(context, specs);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Shared the action items as a calendar file.'),
          ),
        );
      }
    }
    return;
  }

  final plugin = DeviceCalendarPlugin();
  final calendarsResult = await plugin.retrieveCalendars();
  final calendars = calendarsResult.data ?? const <Calendar>[];
  if (calendars.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No calendars found on this device.')),
      );
    }
    return;
  }
  if (!context.mounted) return;
  final calendar = await showModalBottomSheet<Calendar>(
    context: context,
    useSafeArea: true,
    backgroundColor: AppColors.bgCard,
    builder: (sheetContext) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
              child: Text(
                'Choose a calendar',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final cal in calendars)
                    ListTile(
                      leading: const Icon(Icons.calendar_today_rounded),
                      title: Text(cal.name ?? 'Calendar'),
                      subtitle: cal.isReadOnly == true
                          ? const Text('Read only')
                          : null,
                      enabled: cal.isReadOnly != true,
                      onTap: () => Navigator.pop(sheetContext, cal),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
  if (calendar == null) return;

  var added = 0;
  for (final spec in specs) {
    final result = await _createCalendarEvent(calendar, spec);
    if (result != null && result.isSuccess) added++;
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        added > 0
            ? 'Added $added action item${added == 1 ? '' : 's'} to ${calendar.name ?? 'calendar'}.'
            : 'Could not add the action items to the calendar.',
      ),
    ),
  );
  if (skippedUndated && undatedCount > 0) {
    _noticeNeedsDate(context, undatedCount);
  }
}

