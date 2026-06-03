import 'package:test/test.dart';
import 'package:xmppx_time/xmppx_time.dart';

void main() {
  group('xmppDateTime', () {
    test('formats UTC with trailing Z and no fractional seconds', () {
      final d = DateTime.utc(2024, 6, 15, 12, 34, 56, 789);
      expect(xmppDateTime(d), '2024-06-15T12:34:56Z');
    });

    test('handles whole-second instant (no fractional component present)', () {
      final d = DateTime.utc(2024, 1, 2, 3, 4, 5);
      expect(xmppDateTime(d), '2024-01-02T03:04:05Z');
    });

    test('converts local time to UTC', () {
      final d = DateTime.utc(2024, 6, 15, 0, 0, 0).toLocal();
      expect(xmppDateTime(d), '2024-06-15T00:00:00Z');
    });
  });

  group('xmppDate / xmppTime', () {
    test('splits date and time portions', () {
      final d = DateTime.utc(2024, 6, 15, 12, 34, 56);
      expect(xmppDate(d), '2024-06-15');
      expect(xmppTime(d), '12:34:56Z');
    });
  });

  group('xmppOffset', () {
    test('formats sign, hours and minutes with ":" separator', () {
      final s = xmppOffset();
      expect(RegExp(r'^[+-]\d{2}:\d{2}$').hasMatch(s), isTrue,
          reason: 'got "$s"');
    });
  });

  test('defaults to "now" when no argument is provided', () {
    final s = xmppDateTime();
    expect(s.endsWith('Z'), isTrue);
    expect(s.contains('T'), isTrue);
  });
}
