/// When something happened, the way the Devices page says it: "just now",
/// "5 min. ago", "2:05 PM", "yesterday, 2:05 PM", "Dec 3, 2:05 PM".
///
/// [clock] and [monthDay] format a time and a date for the user's locale.
String eventTime(
  DateTime time,
  DateTime now, {
  required String Function(DateTime time) clock,
  required String Function(DateTime time) monthDay,
}) {
  final elapsed = now.difference(time);
  if (elapsed.inSeconds < 60) return 'just now';
  if (elapsed.inMinutes < 60) return '${elapsed.inMinutes} min. ago';
  if (_isSameDay(time, now)) return clock(time);
  if (_isSameDay(time, DateTime(now.year, now.month, now.day - 1))) {
    return 'yesterday, ${clock(time)}';
  }
  return '${monthDay(time)}, ${clock(time)}';
}

bool _isSameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

/// "820 KB", "4.2 MB", "1.3 GB".
String byteCountText(int bytes) {
  if (bytes < 1000) return '$bytes bytes';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1000;
  var unit = 0;
  while (value >= 999.5 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  final digits = value < 10 && unit > 0 ? 1 : 0;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}
