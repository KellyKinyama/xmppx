import 'dart:async';
import 'dart:convert';
import 'dart:math';

/// Pluggable credential store. Today: in-memory PLAIN only.
abstract class UserStore {
  /// Return true iff [user]@[domain] authenticates with [password] via PLAIN.
  ///
  /// May return synchronously (in-memory / SQLite) or asynchronously
  /// (LDAP, REST callout). Callers must always `await` the result.
  FutureOr<bool> authenticatePlain({
    required String user,
    required String password,
    required String domain,
  });

  /// Return the cleartext password for [user], or `null` if unknown.
  /// Required for SCRAM derivation server-side; real deployments would
  /// instead store SCRAM `StoredKey` + `ServerKey` + salt.
  String? lookupPassword(String user);

  /// True iff [user] is known.
  bool exists(String user);

  /// Create [user] with [password]. Returns false if the account already
  /// exists (caller should send `<conflict/>` to the client).
  bool register(String user, String password);

  /// XEP-0484 FAST: issue a fresh one-shot token for [user]. The token
  /// supersedes any previous one. Returns the opaque token string the
  /// server hands back to the client in the SASL2 success element.
  String issueFastToken(String user);

  /// XEP-0484 FAST: true iff [token] is the currently valid token for
  /// [user]. Implementations may rotate (consume-on-use) but the
  /// reference impls keep the token until reissued.
  bool validateFastToken(String user, String token);

  /// XEP-0484 FAST: return the currently issued token for [user], or
  /// `null` if none. Required by HT-SHA-256-NONE which needs the raw
  /// token to compute HMAC-SHA-256(token, "Initiator" | "Responder").
  String? lookupFastToken(String user);

  /// Enumerate all known account local-parts. Optional — default impls
  /// return empty so external/LDAP-backed stores that cannot list users
  /// still satisfy the interface. Admin REST listings use this.
  Iterable<String> listUsers() => const <String>[];

  /// Remove [user]. Returns true iff the account existed and was deleted.
  /// Default no-op (false) for read-only / external stores.
  bool deleteUser(String user) => false;

  /// Replace [user]'s password with [password]. Returns true iff the
  /// account existed and was updated. Default no-op (false) for
  /// read-only / external stores. Used by XEP-0133 #change-user-password.
  bool setPassword(String user, String password) => false;

  /// Mark [user] as disabled so `authenticatePlain` rejects future
  /// logins without deleting the account record. Returns true iff the
  /// account existed (whether or not it was already disabled). Default
  /// no-op (false) for read-only / external stores. Used by XEP-0133
  /// #disable-user.
  bool disableUser(String user) => false;

  /// Clear the disabled flag on [user]. Returns true iff the account
  /// existed and was previously disabled. Default no-op (false). Used by
  /// XEP-0133 #reenable-user.
  bool reenableUser(String user) => false;

  /// True iff [user] is currently flagged disabled. Default false.
  bool isDisabled(String user) => false;

  /// Enumerate all currently-disabled account local-parts. Default empty.
  Iterable<String> listDisabledUsers() => const <String>[];

  /// In-memory store. [users] maps `user` (bare local part) → password.
  factory UserStore.inMemory(Map<String, String> users) =>
      _InMemoryUserStore(Map.of(users));
}

class _InMemoryUserStore implements UserStore {
  _InMemoryUserStore(this._users);
  final Map<String, String> _users;
  final Map<String, String> _fastTokens = {};
  final Set<String> _disabled = <String>{};

  @override
  bool authenticatePlain({
    required String user,
    required String password,
    required String domain,
  }) {
    if (_disabled.contains(user)) return false;
    final stored = _users[user];
    return stored != null && stored == password;
  }

  @override
  String? lookupPassword(String user) => _users[user];

  @override
  bool exists(String user) => _users.containsKey(user);

  @override
  bool register(String user, String password) {
    if (_users.containsKey(user)) return false;
    _users[user] = password;
    return true;
  }

  @override
  String issueFastToken(String user) {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    final tok = base64Url.encode(bytes);
    _fastTokens[user] = tok;
    return tok;
  }

  @override
  bool validateFastToken(String user, String token) {
    final stored = _fastTokens[user];
    return stored != null && stored == token;
  }

  @override
  String? lookupFastToken(String user) => _fastTokens[user];

  @override
  Iterable<String> listUsers() => _users.keys;

  @override
  bool deleteUser(String user) {
    if (!_users.containsKey(user)) return false;
    _users.remove(user);
    _fastTokens.remove(user);
    _disabled.remove(user);
    return true;
  }

  @override
  bool setPassword(String user, String password) {
    if (!_users.containsKey(user)) return false;
    _users[user] = password;
    return true;
  }

  @override
  bool disableUser(String user) {
    if (!_users.containsKey(user)) return false;
    _disabled.add(user);
    return true;
  }

  @override
  bool reenableUser(String user) {
    return _disabled.remove(user);
  }

  @override
  bool isDisabled(String user) => _disabled.contains(user);

  @override
  Iterable<String> listDisabledUsers() => List<String>.unmodifiable(_disabled);
}
