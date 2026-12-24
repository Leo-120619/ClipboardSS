import 'package:clipboard_companion/core/time_text.dart';
import 'package:flutter_test/flutter_test.dart';

/// The same cases are in EventTimeTests.swift and EventTimeTests.cs.
void main() {
  final now = DateTime(2026, 12, 24, 14, 5);
  String text(DateTime time) => eventTime(
    time,
    now,
    clock: (t) => '${t.hour}:${t.minute.toString().padLeft(2, '0')}',
    monthDay: (t) => 'Dec ${t.day}',
  );

  test('says when something happened', () {
    expect(text(now), 'just now');
    expect(text(now.add(const Duration(seconds: 5))), 'just now');
    expect(text(now.subtract(const Duration(seconds: 59))), 'just now');
    expect(text(now.subtract(const Duration(seconds: 60))), '1 min. ago');
    expect(text(now.subtract(const Duration(minutes: 59))), '59 min. ago');
    expect(text(now.subtract(const Duration(minutes: 60))), '13:05');
    expect(text(DateTime(2026, 12, 24, 0, 1)), '0:01');
    expect(text(DateTime(2026, 12, 23, 23, 59)), 'yesterday, 23:59');
    expect(text(DateTime(2026, 12, 22, 23, 59)), 'Dec 22, 23:59');
  });

  test('says how big a file is', () {
    expect(byteCountText(0), '0 bytes');
    expect(byteCountText(999), '999 bytes');
    expect(byteCountText(1000), '1 KB');
    expect(byteCountText(820400), '820 KB');
    expect(byteCountText(999600), '1.0 MB');
    expect(byteCountText(4200000), '4.2 MB');
    expect(byteCountText(88000000), '88 MB');
    expect(byteCountText(1320000000), '1.3 GB');
  });
}
