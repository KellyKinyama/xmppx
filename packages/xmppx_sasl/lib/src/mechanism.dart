import 'dart:async';

import 'credentials.dart';

/// One SASL mechanism (PLAIN, SCRAM-SHA-1, …).
///
/// Symmetric with the npm `saslmechanisms` shape used by xmpp.js: client
/// produces a UTF-8 [response] (caller base64-encodes), optionally
/// consuming server [challenge]s.
abstract class SaslMechanism {
  /// IANA-registered mechanism name as advertised by the server.
  String get name;

  /// `true` if the mechanism may send an `<auth>` payload in its first
  /// frame. `false` (e.g. EXTERNAL with no authzid) sends an empty `<auth>`.
  bool get clientFirst => true;

  /// Produce the next client message given [credentials] and any state
  /// accumulated from prior [challenge]s. Return `null` to send an empty
  /// `<auth>` / `<response>`.
  FutureOr<String?> response(SaslCredentials credentials);

  /// Consume a server challenge (UTF-8 plaintext, already base64-decoded).
  /// Default: ignore — useful for one-shot mechanisms.
  FutureOr<void> challenge(String data) {}
}
