const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "Fri 2 Jan", with the year when asked for or when it is not this year.
String formatDay(DateTime day, {bool year = false, DateTime? now}) {
  final showYear = year || day.year != (now ?? DateTime.now()).year;
  return '${_days[day.weekday - 1]} ${day.day} ${_months[day.month - 1]}'
      '${showYear ? ' ${day.year}' : ''}';
}

String formatTime(DateTime time) {
  final hour = time.hour % 12 == 0 ? 12 : time.hour % 12;
  return '$hour:${time.minute.toString().padLeft(2, '0')} '
      '${time.hour < 12 ? 'AM' : 'PM'}';
}

/// "Fri 2 Jan, 3:00 PM", or only the day for an all-day item.
String formatDue(
  DateTime due, {
  required bool hasTime,
  bool year = false,
  DateTime? now,
}) =>
    '${formatDay(due, year: year, now: now)}${hasTime ? ', ${formatTime(due)}' : ''}';
