({int? seconds, DateTime? date}) parseRetryAfter(
  String? value, {
  required DateTime now,
}) {
  if (value == null) return (seconds: null, date: null);
  final seconds = int.tryParse(value.trim());
  if (seconds != null) return (seconds: seconds, date: null);
  final match = RegExp(
    r'^[A-Za-z]{3}, (\d{2}) ([A-Za-z]{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
  ).firstMatch(value);
  if (match == null) return (seconds: null, date: null);
  const months = [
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
  final month = months.indexOf(match[2]!);
  if (month < 0) return (seconds: null, date: null);
  final date = DateTime.utc(
    int.parse(match[3]!),
    month + 1,
    int.parse(match[1]!),
    int.parse(match[4]!),
    int.parse(match[5]!),
    int.parse(match[6]!),
  );
  return (seconds: null, date: date.isAfter(now) ? date : null);
}
