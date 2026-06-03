import 'package:xmppx_sasl/xmppx_sasl.dart';

/// ANONYMOUS mechanism (RFC 4505).
///
/// Carries an optional `trace` token (UTF-8, ≤255 chars) — useful for
/// the server to log who's connecting without authenticating. We map it
/// from [SaslCredentials.username] when the caller supplied one; an
/// absent or empty username produces an empty `<auth/>` per §3.
class AnonymousMechanism extends SaslMechanism {
  @override
  String get name => 'ANONYMOUS';

  @override
  bool get clientFirst => true;

  @override
  String? response(SaslCredentials creds) {
    final trace = creds.username;
    if (trace == null || trace.isEmpty) return null;
    return trace;
  }
}

/// Register ANONYMOUS on a [SaslFactory]. Do this only when the calling
/// code is happy to authenticate without credentials — the mechanism
/// will be picked automatically if the server advertises it and no
/// higher-priority mechanism is registered.
void registerAnonymous(SaslFactory factory) {
  factory.register('ANONYMOUS', AnonymousMechanism.new);
}
