import 'package:device_calendar/device_calendar.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import '../platform/actions_platform.dart';
import '../state/action_inbox.dart';

/// Raised when an event could not be saved, with a user-facing message.
class CalendarException implements Exception {
  const CalendarException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Writes to-dos into the phone's calendar.
class CalendarService {
  late final _plugin = DeviceCalendarPlugin();

  Future<bool> requestAccess() async =>
      (await _plugin.requestPermissions()).data ?? false;

  Future<List<Calendar>> writableCalendars() async => sortCalendars([
    for (final calendar
        in (await _plugin.retrieveCalendars()).data ?? const <Calendar>[])
      if (calendar.isReadOnly != true && calendar.id != null) calendar,
  ]);

  /// Puts each account's own calendar before the others, which are often
  /// shared with a class or team.
  @visibleForTesting
  static List<Calendar> sortCalendars(List<Calendar> calendars) {
    final own = calendars.where((c) => c.name == c.accountName).toList();
    return [...own, ...calendars.where((c) => !own.contains(c))];
  }

  /// Whether access was given before, without asking for it.
  Future<bool> hasAccess() async {
    try {
      return (await _plugin.hasPermissions()).data ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Title of the event that was on between [start] and [end], if any.
  Future<String?> eventAt(DateTime start, DateTime end) async {
    try {
      final params = RetrieveEventsParams(
        startDate: start.subtract(_early),
        endDate: end.add(_early),
      );
      final events = <Event>[];
      for (final calendar in await writableCalendars()) {
        final found = await _plugin.retrieveEvents(calendar.id, params);
        events.addAll(found.data ?? const <Event>[]);
      }
      return pickEvent(events, start, end)?.title?.trim();
    } catch (error) {
      debugPrint('[Calendar] could not look up events: $error');
      return null;
    }
  }

  /// People press record a little before a meeting starts.
  static const _early = Duration(minutes: 10);

  /// Longer entries, such as "Work" or a trip, say little about one talk.
  static const _longest = Duration(hours: 5);

  /// The event that covers most of the recording. When two cover the same,
  /// the one that began closest to it.
  @visibleForTesting
  static Event? pickEvent(List<Event> events, DateTime start, DateTime end) {
    final length = end.difference(start);
    (Event, Duration, Duration)? best;
    for (final event in events) {
      final from = event.start?.subtract(_early);
      final to = event.end;
      if (from == null ||
          to == null ||
          event.allDay == true ||
          event.status == EventStatus.Canceled ||
          (event.title?.trim().isEmpty ?? true) ||
          to.difference(event.start!) > _longest) {
        continue;
      }
      final covered = (to.isBefore(end) ? to : end).difference(
        from.isAfter(start) ? from : start,
      );
      // At least half, so the end of the meeting before does not count.
      if (covered.isNegative || covered * 2 < length || !to.isAfter(start)) {
        continue;
      }
      final distance = event.start!.difference(start).abs();
      if (best == null ||
          covered > best.$2 ||
          covered == best.$2 && distance < best.$3) {
        best = (event, covered, distance);
      }
    }
    return best?.$1;
  }

  /// Creates the event, or updates it when [item] already has one. Returns
  /// the event's id.
  Future<String> save(ActionItem item, String calendarId) async {
    // Creating the plugin also loads the time zone database.
    final plugin = _plugin;
    final event = buildEvent(item, calendarId, await _deviceLocation());
    final result = await plugin.createOrUpdateEvent(event);
    final id = result?.data;
    if (result == null || !result.isSuccess || id == null || id.isEmpty) {
      throw const CalendarException(
        'The calendar did not accept this event. Check calendar access, or '
        'choose another calendar.',
      );
    }
    return id;
  }

  /// The plugin's own `local` is always UTC, so ask the phone.
  static Future<Location> _deviceLocation() async {
    final name = await ActionsPlatform.instance.timeZone();
    return timeZoneDatabase.locations[name] ?? UTC;
  }

  @visibleForTesting
  static Event buildEvent(
    ActionItem item,
    String calendarId,
    Location location,
  ) {
    final due = item.due!;
    final TZDateTime start;
    final TZDateTime end;
    if (item.hasTime) {
      start = TZDateTime.from(due, location);
      end = start.add(Duration(minutes: item.durationMinutes ?? 60));
    } else {
      // The plugin takes the last day and adds the closing midnight itself.
      start = TZDateTime.utc(due.year, due.month, due.day);
      end = start;
    }
    return Event(
      calendarId,
      eventId: item.eventId,
      title: item.title,
      start: start,
      end: end,
      allDay: !item.hasTime,
      // Android's calendar crashes on an update without a status.
      status: EventStatus.Confirmed,
      description: [
        if (item.owner != null) 'Who: ${item.owner}',
        'From a recording: "${item.evidence}"',
      ].join('\n'),
      // Half an hour before, or 9:00 the day before for all-day items.
      reminders: [Reminder(minutes: item.hasTime ? 30 : 15 * 60)],
    );
  }
}
