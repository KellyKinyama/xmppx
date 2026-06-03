import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Hash family used by a SCRAM mechanism (RFC 5802 §4 / RFC 7677).
///
/// Wraps a [Hash] from `package:crypto` together with the IANA hash
/// name suffix (`SHA-1`, `SHA-256`, ...) and the digest length. Used
/// to drive [pbkdf2], [scramHmac], [scramHash] and the generic
/// [ScramServerExchange] / `ScramMechanism` over either SHA-1 or
/// SHA-256 without code duplication.
class ScramAlgo {
  const ScramAlgo({
    required this.suffix,
    required this.hash,
    required this.hLen,
  });

  /// IANA hash name suffix (e.g. `SHA-1`, `SHA-256`). The full SASL
  /// mechanism name is `SCRAM-$suffix`.
  final String suffix;
  final Hash hash;
  final int hLen;

  String get mechanismName => 'SCRAM-$suffix';
}

/// SCRAM-SHA-1 algorithm (RFC 5802).
const ScramAlgo scramSha1Algo = ScramAlgo(
  suffix: 'SHA-1',
  hash: sha1,
  hLen: 20,
);

/// SCRAM-SHA-256 algorithm (RFC 7677).
const ScramAlgo scramSha256Algo = ScramAlgo(
  suffix: 'SHA-256',
  hash: sha256,
  hLen: 32,
);

/// PBKDF2-HMAC-[algo] (RFC 8018 §5.2). dkLen defaults to `algo.hLen`.
Uint8List pbkdf2(
  ScramAlgo algo,
  List<int> password,
  List<int> salt,
  int iterations, {
  int? dkLen,
}) {
  final hLen = algo.hLen;
  final outLen = dkLen ?? hLen;
  final blocks = (outLen / hLen).ceil();
  final out = Uint8List(blocks * hLen);
  final hmac = Hmac(algo.hash, password);
  for (var i = 1; i <= blocks; i++) {
    final u1Input = Uint8List(salt.length + 4)
      ..setRange(0, salt.length, salt)
      ..[salt.length] = (i >> 24) & 0xff
      ..[salt.length + 1] = (i >> 16) & 0xff
      ..[salt.length + 2] = (i >> 8) & 0xff
      ..[salt.length + 3] = i & 0xff;
    final u = hmac.convert(u1Input).bytes;
    final t = Uint8List.fromList(u);
    var prev = u;
    for (var j = 2; j <= iterations; j++) {
      final next = hmac.convert(prev).bytes;
      for (var k = 0; k < hLen; k++) {
        t[k] ^= next[k];
      }
      prev = next;
    }
    out.setRange((i - 1) * hLen, i * hLen, t);
  }
  return Uint8List.sublistView(out, 0, outLen);
}

List<int> scramHmac(ScramAlgo algo, List<int> key, List<int> data) =>
    Hmac(algo.hash, key).convert(data).bytes;

List<int> scramHash(ScramAlgo algo, List<int> data) =>
    algo.hash.convert(data).bytes;

/// SHA-1 convenience wrappers, retained for callers that hard-code SHA-1.
Uint8List pbkdf2HmacSha1(List<int> password, List<int> salt, int iterations) =>
    pbkdf2(scramSha1Algo, password, salt, iterations);

List<int> hmacSha1(List<int> key, List<int> data) =>
    scramHmac(scramSha1Algo, key, data);

List<int> sha1Bytes(List<int> data) => scramHash(scramSha1Algo, data);

List<int> xor(List<int> a, List<int> b) {
  final out = Uint8List(a.length);
  for (var i = 0; i < a.length; i++) {
    out[i] = a[i] ^ b[i];
  }
  return out;
}

/// SASLprep-lite: per RFC 4013 we'd normalize, map, and prohibit. We
/// pass the raw UTF-8 bytes through — adequate for tests with ASCII
/// passwords. TODO: real SASLprep if/when we need it.
List<int> saslprepBytes(String s) => utf8.encode(s);

/// SCRAM username encoding: `=` → `=3D`, `,` → `=2C`.
String saslName(String s) => s.replaceAll('=', '=3D').replaceAll(',', '=2C');

/// Parse a comma-separated `k=v[,k=v]*` SCRAM attribute string into a map.
/// Values may legitimately contain `=` (e.g. base64 padding) so split only
/// on the FIRST `=` of each chunk.
Map<String, String> parseScramAttrs(String s) {
  final out = <String, String>{};
  for (final part in s.split(',')) {
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    if (eq < 0) continue;
    out[part.substring(0, eq)] = part.substring(eq + 1);
  }
  return out;
}

/// Server-side SCRAM-SHA-1 exchange. The caller (server SASL handler)
/// drives this: feed [clientFirst] / [clientFinal], read [serverFirst] /
/// [serverFinal] / [verifyComplete].
class ScramServerExchange {
  ScramServerExchange({
    required this.serverNonce,
    required this.salt,
    required this.iterationCount,
    required this.lookupPassword,
    this.algo = scramSha1Algo,
  });

  /// SCRAM hash family. Defaults to SHA-1 for backwards compatibility.
  final ScramAlgo algo;

  /// Server's random nonce, base64-encoded ASCII (no `,`).
  final String serverNonce;
  final List<int> salt;
  final int iterationCount;

  /// Returns the cleartext password for [user] (or `null` if unknown).
  /// Real deployments would store StoredKey + ServerKey + salt and skip
  /// the PBKDF2 here; in-memory test stores keep plaintext.
  final String? Function(String user) lookupPassword;

  String? _username;
  String? _clientNonce;
  String? _clientFirstBare;
  String? _serverFirstMessage;
  // ignore: unused_field  // SCRAM intermediate kept for future channel-binding work
  List<int>? _saltedPassword;

  String? get username => _username;

  /// Consume the client's first SCRAM message (already base64-decoded
  /// from `<auth>`). Returns the server-first message to send as a
  /// `<challenge>` (base64-encoded by the caller).
  String handleClientFirst(String clientFirst) {
    // Strip GS2 header: either `n,,` or `y,,` or `p=...,...,`. The bare
    // client-first starts after the second comma.
    final firstComma = clientFirst.indexOf(',');
    if (firstComma < 0) throw ScramProtoError('missing GS2 header');
    final secondComma = clientFirst.indexOf(',', firstComma + 1);
    if (secondComma < 0) throw ScramProtoError('missing GS2 header');
    final bare = clientFirst.substring(secondComma + 1);
    _clientFirstBare = bare;
    final attrs = parseScramAttrs(bare);
    final n = attrs['n'];
    final r = attrs['r'];
    if (n == null || r == null) throw ScramProtoError('missing n / r');
    _username = n;
    _clientNonce = r;
    final saltB64 = base64.encode(salt);
    _serverFirstMessage = 'r=$r$serverNonce,s=$saltB64,i=$iterationCount';
    return _serverFirstMessage!;
  }

  /// Consume the client's final SCRAM message. On success returns the
  /// server-final message (`v=...`); throws on auth failure.
  String handleClientFinal(String clientFinal) {
    final attrs = parseScramAttrs(clientFinal);
    final c = attrs['c'];
    final r = attrs['r'];
    final p = attrs['p'];
    if (c == null || r == null || p == null) {
      throw ScramProtoError('missing c / r / p');
    }
    final expectedR = (_clientNonce ?? '') + serverNonce;
    if (r != expectedR) throw ScramAuthError('nonce mismatch');

    final password = lookupPassword(_username!);
    if (password == null) throw ScramAuthError('unknown user');

    final saltedPassword = pbkdf2(
      algo,
      saslprepBytes(password),
      salt,
      iterationCount,
    );
    _saltedPassword = saltedPassword;
    final clientKey = scramHmac(algo, saltedPassword, utf8.encode('Client Key'));
    final storedKey = scramHash(algo, clientKey);

    final clientFinalNoProof = clientFinal.substring(
      0,
      clientFinal.lastIndexOf(',p='),
    );
    final authMessage =
        '${_clientFirstBare!},${_serverFirstMessage!},$clientFinalNoProof';
    final clientSignature =
        scramHmac(algo, storedKey, utf8.encode(authMessage));
    final clientProofExpected = xor(clientKey, clientSignature);
    List<int> providedProof;
    try {
      providedProof = base64.decode(p);
    } catch (_) {
      throw ScramAuthError('bad client proof encoding');
    }
    if (!_constTimeEq(providedProof, clientProofExpected)) {
      throw ScramAuthError('client proof mismatch');
    }
    final serverKey = scramHmac(algo, saltedPassword, utf8.encode('Server Key'));
    final serverSignature = scramHmac(algo, serverKey, utf8.encode(authMessage));
    return 'v=${base64.encode(serverSignature)}';
  }
}

bool _constTimeEq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// Thrown when the client violates SCRAM framing — server replies
/// `<failure><malformed-request/></failure>`.
class ScramProtoError implements Exception {
  ScramProtoError(this.message);
  final String message;
  @override
  String toString() => 'SCRAM protocol error: $message';
}

/// Thrown on authentication failure — server replies
/// `<failure><not-authorized/></failure>`.
class ScramAuthError implements Exception {
  ScramAuthError(this.message);
  final String message;
  @override
  String toString() => 'SCRAM auth error: $message';
}
