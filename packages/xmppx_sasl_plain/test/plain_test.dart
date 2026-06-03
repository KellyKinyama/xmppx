import 'package:test/test.dart';
import 'package:xmppx_sasl/xmppx_sasl.dart';
import 'package:xmppx_sasl_plain/xmppx_sasl_plain.dart';

void main() {
  test('registerPlain hooks PLAIN into a factory', () {
    final f = SaslFactory();
    registerPlain(f);
    expect(f.names, ['PLAIN']);
    final m = f.create(['PLAIN', 'SCRAM-SHA-1'])!;
    expect(m.name, 'PLAIN');
    expect(m.clientFirst, isTrue);
  });

  test('PLAIN response wire-format', () {
    final m = PlainMechanism();
    expect(
      m.response(const SaslCredentials(username: 'u', password: 'p')),
      '\u0000u\u0000p',
    );
  });
}
