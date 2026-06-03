/// User-supplied SASL inputs handed to each mechanism.
///
/// xmpp.js mirrors the option names from the legacy `sasl` package; we keep
/// them so call sites translate 1:1.
class SaslCredentials {
  const SaslCredentials({
    this.username,
    this.password,
    this.authzid,
    this.server,
    this.host,
    this.realm,
    this.serviceType = 'xmpp',
    this.serviceName,
  });

  /// Authentication identity (the user logging in).
  final String? username;

  /// Plaintext password.
  final String? password;

  /// Authorization identity, if requesting a different role than [username].
  final String? authzid;

  /// XMPP domain (host) the entity is authenticating to.
  final String? server;
  final String? host;
  final String? realm;
  final String serviceType;
  final String? serviceName;
}
