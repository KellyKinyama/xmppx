// LDAP-backed [UserStore] adapter.
//
// Authenticates PLAIN passwords by attempting an LDAP simple-bind against
// an external directory. SCRAM is not supported (the directory never
// exposes a cleartext or SCRAM-derived secret), nor are FAST tokens nor
// account creation: this is a read-only credential checker.
//
// The bind DN is templated from the bare local-part of the JID via
// [bindDnTemplate], substituting `%u`. Typical templates:
//   * `uid=%u,ou=people,dc=example,dc=com`
//   * `%u@example.com`               (Active Directory userPrincipalName)
//   * `CN=%u,CN=Users,DC=example,DC=com`

import 'dart:async';

import 'package:xmppx_server/xmppx_server.dart';

import 'ldap_client.dart';

/// [UserStore] backed by LDAP simple-bind.
class LdapUserStore implements UserStore {
  LdapUserStore({
    required this.client,
    required this.bindDnTemplate,
    Duration plainCacheTtl = const Duration(minutes: 5),
  }) : _plainCacheTtl = plainCacheTtl;

  final LdapClient client;
  final String bindDnTemplate;

  // Small, hash-keyed positive-result cache to avoid hammering the
  // directory under SASL re-auth storms. Negative results are NEVER
  // cached — we want bad-password lockouts and password changes to
  // take effect immediately.
  final Map<String, DateTime> _positiveCache = {};
  final Duration _plainCacheTtl;

  String _dn(String user) => bindDnTemplate.replaceAll('%u', user);

  String _cacheKey(String user, String password) {
    // Cheap hash; we intentionally do not store the password.
    return '$user::${password.hashCode}';
  }

  @override
  Future<bool> authenticatePlain({
    required String user,
    required String password,
    required String domain,
  }) async {
    final key = _cacheKey(user, password);
    final hit = _positiveCache[key];
    if (hit != null &&
        DateTime.now().difference(hit) < _plainCacheTtl) {
      return true;
    }
    final r = await client.simpleBind(bindDn: _dn(user), password: password);
    if (r.success) {
      _positiveCache[key] = DateTime.now();
      return true;
    }
    return false;
  }

  @override
  bool exists(String user) {
    // We can't list LDAP without a search op (out of scope). Treat
    // every JID as potentially existing; failed binds during PLAIN
    // surface as `<not-authorized/>` which is the same UX a missing
    // account produces.
    return true;
  }

  @override
  String? lookupPassword(String user) => null;

  @override
  bool register(String user, String password) => false;

  @override
  bool setPassword(String user, String password) => false;

  @override
  String issueFastToken(String user) => throw UnsupportedError(
        'LdapUserStore does not issue FAST tokens',
      );

  @override
  bool validateFastToken(String user, String token) => false;

  @override
  String? lookupFastToken(String user) => null;

  @override
  Iterable<String> listUsers() => const <String>[];

  @override
  bool deleteUser(String user) => false;

  @override
  bool disableUser(String user) => false;

  @override
  bool reenableUser(String user) => false;

  @override
  bool isDisabled(String user) => false;

  @override
  Iterable<String> listDisabledUsers() => const <String>[];
}
