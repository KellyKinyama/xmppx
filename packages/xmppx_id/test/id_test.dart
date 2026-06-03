import 'package:test/test.dart';
import 'package:xmppx_id/xmppx_id.dart';

void main() {
  test('default length is 10, charset is [a-z0-9]', () {
    for (var i = 0; i < 100; i++) {
      final s = stanzaId();
      expect(s.length, 10);
      expect(RegExp(r'^[a-z0-9]+$').hasMatch(s), isTrue);
    }
  });

  test('produces distinct ids', () {
    final s = {for (var i = 0; i < 1000; i++) stanzaId()};
    expect(s.length, 1000);
  });
}
