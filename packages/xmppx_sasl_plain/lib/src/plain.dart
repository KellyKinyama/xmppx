import 'package:xmppx_sasl/xmppx_sasl.dart';

/// PLAIN mechanism (RFC 4616): single `\0authzid\0authcid\0password` frame.
///
/// PLAIN sends the password in cleartext — only register it on encrypted or
/// trusted transports.
class PlainMechanism extends SaslMechanism {
  @override
  String get name => 'PLAIN';

  @override
  bool get clientFirst => true;

  @override
  String response(SaslCredentials creds) {
    if (creds.username == null) {
      throw ArgumentError('PLAIN: username is required');
    }
    if (creds.password == null) {
      throw ArgumentError('PLAIN: password is required');
    }
    final authzid = creds.authzid ?? '';
    return '$authzid\u0000${creds.username}\u0000${creds.password}';
  }
}

/// Register PLAIN on a [SaslFactory].
void registerPlain(SaslFactory factory) {
  factory.register('PLAIN', PlainMechanism.new);
}
