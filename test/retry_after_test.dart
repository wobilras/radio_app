import 'package:flutter_test/flutter_test.dart';
import 'package:radio_app/data/retry_after.dart';

void main() {
  final now = DateTime.utc(2026, 11, 27, 12);
  const ignored = (seconds: null, date: null);
  final cases = <String?, ({int? seconds, DateTime? date})>{
    ' 30 ': (seconds: 30, date: null),
    '0': (seconds: 0, date: null),
    '-1': (seconds: -1, date: null),
    '90000': (seconds: 90000, date: null),
    'Fri, 27 Nov 2026 12:01:00 GMT': (
      seconds: null,
      date: DateTime.utc(2026, 11, 27, 12, 1),
    ),
    'Fri, 27 Nov 2026 12:00:00 GMT': ignored,
    'Thu, 26 Nov 2026 12:00:00 GMT': ignored,
    'Fri, 27 Nov 2026 12:01:00 GMT ': ignored,
    'Fri, 27 Xxx 2026 12:01:00 GMT': ignored,
    'later': ignored,
    null: ignored,
  };

  for (final entry in cases.entries) {
    test('parses Retry-After ${entry.key ?? "without header"}', () {
      expect(parseRetryAfter(entry.key, now: now), entry.value);
    });
  }
}
