import 'dart:convert';
import 'dart:math';

import 'package:xmppx_sasl/xmppx_sasl.dart';

import 'scram_core.dart';

/// Generic SCRAM client mechanism (RFC 5802 / RFC 7677), parameterized
/// by [ScramAlgo].
///
/// State machine, driven by the SASL runner:
/// 1. `clientFirst=true` → first `response()` returns `n,,n=USER,r=NONCE`.
/// 2. `challenge(serverFirst)` parses `r,s,i`.
/// 3. `response()` returns the client-final message including the
///    `p=` proof.
/// 4. `challenge(serverFinal)` verifies `v=` server signature.
/// 5. Final `response()` returns `null` (empty response).
class ScramMechanism extends SaslMechanism {
  ScramMechanism(this.algo, {Random? random})
      : _random = random ?? Random.secure();

  final ScramAlgo algo;
  final Random _random;

  @override
  String get name => algo.mechanismName;

  @override
  bool get clientFirst => true;

  int _step = 0;
  late String _clientNonce;
  late String _clientFirstBare;
  String? _serverFirstMessage;
  // ignore: unused_field  // kept for future RFC 5802 server-signature debugging
  String? _clientFinalNoProof;
  List<int>? _expectedServerSignature;

  String _genNonce([int byteLen = 18]) {
    final bytes = List<int>.generate(byteLen, (_) => _random.nextInt(256));
    // RFC 5802: nonce printable, no `,`. base64 is safe (no commas).
    return base64.encode(bytes);
  }

  @override
  String? response(SaslCredentials creds) {
    switch (_step) {
      case 0:
        if (creds.username == null) {
          throw ArgumentError('$name: username is required');
        }
        _clientNonce = _genNonce();
        _clientFirstBare = 'n=${saslName(creds.username!)},r=$_clientNonce';
        _step = 1;
        return 'n,,$_clientFirstBare';
      case 1:
        if (creds.password == null) {
          throw ArgumentError('$name: password is required');
        }
        final attrs = parseScramAttrs(_serverFirstMessage!);
        final r = attrs['r'];
        final s = attrs['s'];
        final i = attrs['i'];
        if (r == null || s == null || i == null) {
          throw StateError('SCRAM: server-first missing r/s/i');
        }
        if (!r.startsWith(_clientNonce)) {
          throw StateError('SCRAM: server nonce does not extend client nonce');
        }
        final salt = base64.decode(s);
        final iter = int.parse(i);
        final saltedPassword = pbkdf2(
          algo,
          saslprepBytes(creds.password!),
          salt,
          iter,
        );
        final clientKey =
            scramHmac(algo, saltedPassword, utf8.encode('Client Key'));
        final storedKey = scramHash(algo, clientKey);
        const channelBinding = 'biws'; // base64('n,,')
        final clientFinalNoProof = 'c=$channelBinding,r=$r';
        final authMessage =
            '$_clientFirstBare,$_serverFirstMessage,$clientFinalNoProof';
        final clientSignature =
            scramHmac(algo, storedKey, utf8.encode(authMessage));
        final clientProof = xor(clientKey, clientSignature);
        final serverKey =
            scramHmac(algo, saltedPassword, utf8.encode('Server Key'));
        _expectedServerSignature =
            scramHmac(algo, serverKey, utf8.encode(authMessage));
        _clientFinalNoProof = clientFinalNoProof;
        _step = 2;
        return '$clientFinalNoProof,p=${base64.encode(clientProof)}';
      case 2:
        // Server-final has already been verified in challenge(); nothing
        // more to send. SASL runner expects null/empty response back.
        return null;
      default:
        throw StateError('$name: unexpected response step $_step');
    }
  }

  @override
  void challenge(String data) {
    if (_step == 1) {
      _serverFirstMessage = data;
      return;
    }
    if (_step == 2) {
      final attrs = parseScramAttrs(data);
      final v = attrs['v'];
      if (v == null) {
        throw StateError('SCRAM: server-final missing v');
      }
      final got = base64.decode(v);
      final expected = _expectedServerSignature!;
      if (got.length != expected.length) {
        throw StateError('SCRAM: server signature mismatch');
      }
      var d = 0;
      for (var i = 0; i < got.length; i++) {
        d |= got[i] ^ expected[i];
      }
      if (d != 0) {
        throw StateError('SCRAM: server signature mismatch');
      }
      return;
    }
    throw StateError('$name: unexpected challenge at step $_step');
  }
}

/// SCRAM-SHA-1 client mechanism (RFC 5802).
class ScramSha1Mechanism extends ScramMechanism {
  ScramSha1Mechanism({super.random}) : super(scramSha1Algo);
}

/// SCRAM-SHA-256 client mechanism (RFC 7677).
class ScramSha256Mechanism extends ScramMechanism {
  ScramSha256Mechanism({super.random}) : super(scramSha256Algo);
}

/// Register SCRAM-SHA-1 on a [SaslFactory].
void registerScramSha1(SaslFactory factory) {
  factory.register('SCRAM-SHA-1', ScramSha1Mechanism.new);
}

/// Register SCRAM-SHA-256 on a [SaslFactory].
void registerScramSha256(SaslFactory factory) {
  factory.register('SCRAM-SHA-256', ScramSha256Mechanism.new);
}
