// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// SCRAM-SHA-1 / SCRAM-SHA-256 correctness tests. The package ships ~407
// lines of crypto (PBKDF2, HMAC chaining, GS2 parsing, server-side
// challenge/response state machine) that previously had zero in-package
// coverage despite being a transitive dependency of xmppx_client,
// xmppx_server and xmppx_sasl_scram_sha256.
//
// We exercise:
//   * RFC 6070 PBKDF2-HMAC-SHA-1 standard vectors,
//   * RFC 5802 §5 canonical SCRAM-SHA-1 exchange (user/pencil),
//   * saslName escaping + parseScramAttrs base64-padding handling,
//   * ScramServerExchange happy path against the client mechanism,
//   * negative paths: unknown user, wrong password (bad proof), nonce
//     mismatch, malformed GS2 header, malformed client-final,
//   * client-side server-signature verification (good + tampered),
//   * SCRAM-SHA-256 round-trip parity.

import 'dart:convert';
import 'dart:math';

import 'package:test/test.dart';
import 'package:xmppx_sasl/xmppx_sasl.dart';
import 'package:xmppx_sasl_scram_sha1/xmppx_sasl_scram_sha1.dart';
import 'package:xmppx_sasl_scram_sha1/src/scram_core.dart'
    show pbkdf2, pbkdf2HmacSha1, saslName, parseScramAttrs, xor, saslprepBytes;

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Deterministic [Random] that yields a preset byte stream — lets us
/// pin client nonces and salts to RFC test vectors.
class _SeededRandom implements Random {
  _SeededRandom(this._bytes);
  final List<int> _bytes;
  int _i = 0;

  @override
  int nextInt(int max) {
    // [ScramMechanism] always calls with max=256 to fill nonce bytes.
    if (max != 256) {
      throw UnsupportedError('seeded random only supports nextInt(256)');
    }
    return _bytes[_i++ % _bytes.length] & 0xff;
  }

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

void main() {
  group('pbkdf2-HMAC-SHA-1 (RFC 6070)', () {
    test('P=password,S=salt,c=1,dkLen=20', () {
      final dk = pbkdf2HmacSha1(utf8.encode('password'), utf8.encode('salt'), 1);
      expect(_hex(dk), '0c60c80f961f0e71f3a9b524af6012062fe037a6');
    });

    test('P=password,S=salt,c=2,dkLen=20', () {
      final dk = pbkdf2HmacSha1(utf8.encode('password'), utf8.encode('salt'), 2);
      expect(_hex(dk), 'ea6c014dc72d6f8ccd1ed92ace1d41f0d8de8957');
    });

    test('P=password,S=salt,c=4096,dkLen=20', () {
      final dk =
          pbkdf2HmacSha1(utf8.encode('password'), utf8.encode('salt'), 4096);
      expect(_hex(dk), '4b007901b765489abead49d926f721d065a429c1');
    });

    test('multi-block output (dkLen=25, c=4096)', () {
      final dk = pbkdf2(
        scramSha1Algo,
        utf8.encode('passwordPASSWORDpassword'),
        utf8.encode('saltSALTsaltSALTsaltSALTsaltSALTsalt'),
        4096,
        dkLen: 25,
      );
      expect(
        _hex(dk),
        '3d2eec4fe41c849b80c8d83662c0e44a8b291a964cf2f07038',
      );
    });
  });

  group('helpers', () {
    test('saslName escapes "=" and ","', () {
      expect(saslName('a=b,c'), r'a=3Db=2Cc');
      expect(saslName('plain'), 'plain');
    });

    test('parseScramAttrs splits on first "=" only', () {
      // base64 values may include "=" padding; must survive parsing.
      final m = parseScramAttrs('r=ab=cd,s=QSXCR+Q6sek8bf92==,i=4096');
      expect(m['r'], 'ab=cd');
      expect(m['s'], 'QSXCR+Q6sek8bf92==');
      expect(m['i'], '4096');
    });

    test('xor of equal-length buffers', () {
      expect(xor([0x0f, 0xff], [0xaa, 0x55]), [0xa5, 0xaa]);
    });
  });

  group('RFC 5802 §5 canonical SCRAM-SHA-1 exchange (user/pencil)', () {
    // Vector from RFC 5802 §5:
    //   client-first   = "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL"
    //   server-first   = "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,
    //                     s=QSXCR+Q6sek8bf92,i=4096"
    //   client-final   = "c=biws,r=...3rfcNHYJY1ZVvWVs7j,
    //                     p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts="
    //   server-final   = "v=rmF9pqV8S7suAoZWja4dJRkFsKQ="
    const clientNonce = 'fyko+d2lbbFgONRv9qkxdawL';
    const serverNonce = '3rfcNHYJY1ZVvWVs7j';
    final salt = base64.decode('QSXCR+Q6sek8bf92');
    const iter = 4096;

    test('server side derives expected server-final v=', () {
      final ex = ScramServerExchange(
        serverNonce: serverNonce,
        salt: salt,
        iterationCount: iter,
        lookupPassword: (u) => u == 'user' ? 'pencil' : null,
      );
      final sf = ex.handleClientFirst('n,,n=user,r=$clientNonce');
      expect(sf, 'r=$clientNonce$serverNonce,s=QSXCR+Q6sek8bf92,i=$iter');

      const clientFinal =
          'c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,'
          'p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=';
      final v = ex.handleClientFinal(clientFinal);
      expect(v, 'v=rmF9pqV8S7suAoZWja4dJRkFsKQ=');
      expect(ex.username, 'user');
    });

    test('client mechanism produces the canonical client-first/-final', () {
      // base64-encode 18 zero bytes -> "AAAAAAAAAAAAAAAAAAAAAAAA"; we
      // need the *base64 of the nonce bytes* to equal clientNonce, so
      // decode the RFC clientNonce back to bytes and feed those.
      final nonceBytes = base64.decode(clientNonce);
      expect(nonceBytes.length, 18);

      final mech = ScramSha1Mechanism(random: _SeededRandom(nonceBytes));
      final creds = SaslCredentials(username: 'user', password: 'pencil');

      final cf = mech.response(creds);
      expect(cf, 'n,,n=user,r=$clientNonce');

      mech.challenge('r=$clientNonce$serverNonce,s=QSXCR+Q6sek8bf92,i=$iter');
      final cfin = mech.response(creds);
      expect(
        cfin,
        'c=biws,r=$clientNonce$serverNonce,'
        'p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=',
      );

      // Server-final verification must succeed.
      mech.challenge('v=rmF9pqV8S7suAoZWja4dJRkFsKQ=');
      expect(mech.response(creds), isNull);
    });
  });

  group('ScramServerExchange — negative paths', () {
    final salt = utf8.encode('NaCl-NaCl');
    ScramServerExchange newEx({
      String? Function(String)? lookup,
    }) =>
        ScramServerExchange(
          serverNonce: 'SRVNONCE',
          salt: salt,
          iterationCount: 4096,
          lookupPassword:
              lookup ?? (u) => u == 'alice' ? 'correcthorse' : null,
        );

    test('missing GS2 header throws ScramProtoError', () {
      expect(
        () => newEx().handleClientFirst('n=alice,r=AAA'),
        throwsA(isA<ScramProtoError>()),
      );
    });

    test('missing n/r in client-first throws ScramProtoError', () {
      expect(
        () => newEx().handleClientFirst('n,,n=alice'),
        throwsA(isA<ScramProtoError>()),
      );
    });

    test('missing c/r/p in client-final throws ScramProtoError', () {
      final ex = newEx();
      ex.handleClientFirst('n,,n=alice,r=CNONCE');
      expect(
        () => ex.handleClientFinal('c=biws,r=CNONCESRVNONCE'),
        throwsA(isA<ScramProtoError>()),
      );
    });

    test('nonce mismatch throws ScramAuthError', () {
      final ex = newEx();
      ex.handleClientFirst('n,,n=alice,r=CNONCE');
      expect(
        () => ex.handleClientFinal('c=biws,r=WRONG,p=AAAA'),
        throwsA(isA<ScramAuthError>()),
      );
    });

    test('unknown user throws ScramAuthError', () {
      final ex = newEx();
      ex.handleClientFirst('n,,n=eve,r=CNONCE');
      expect(
        () => ex.handleClientFinal(
          'c=biws,r=CNONCESRVNONCE,p=AAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        ),
        throwsA(isA<ScramAuthError>()),
      );
    });

    test('wrong password yields client-proof mismatch (ScramAuthError)',
        () async {
      // Drive a real client mech against a server expecting "right",
      // then run a *second* server against the *same* client messages
      // but with lookup returning "wrong".
      final nonceBytes = List<int>.filled(18, 0x42);
      final clientNonce = base64.encode(nonceBytes);
      final mech = ScramSha1Mechanism(random: _SeededRandom(nonceBytes));
      final creds = SaslCredentials(username: 'alice', password: 'right');
      final cf = mech.response(creds)!;
      const srvNonce = 'SRVNONCE';
      final ex = newEx(lookup: (u) => u == 'alice' ? 'wrong' : null);
      ex.handleClientFirst(cf);
      mech.challenge('r=$clientNonce$srvNonce,'
          's=${base64.encode(salt)},i=4096');
      final cfin = mech.response(creds)!;
      expect(
        () => ex.handleClientFinal(cfin),
        throwsA(isA<ScramAuthError>()),
      );
    });

    test('bad base64 in client proof throws ScramAuthError', () {
      final ex = newEx();
      ex.handleClientFirst('n,,n=alice,r=CNONCE');
      expect(
        () => ex.handleClientFinal('c=biws,r=CNONCESRVNONCE,p=!!!not-b64!!!'),
        throwsA(isA<ScramAuthError>()),
      );
    });
  });

  group('ScramMechanism client-side', () {
    test('rejects tampered server signature with StateError', () {
      final nonceBytes = List<int>.filled(18, 7);
      final clientNonce = base64.encode(nonceBytes);
      final mech = ScramSha1Mechanism(random: _SeededRandom(nonceBytes));
      final creds = SaslCredentials(username: 'user', password: 'pencil');
      mech.response(creds);
      mech.challenge('r=${clientNonce}SRV,s=${base64.encode([1, 2, 3])},'
          'i=4096');
      mech.response(creds);
      expect(
        () => mech.challenge('v=${base64.encode(List.filled(20, 0))}'),
        throwsA(isA<StateError>()),
      );
    });

    test('missing v= in server-final throws StateError', () {
      final nonceBytes = List<int>.filled(18, 9);
      final clientNonce = base64.encode(nonceBytes);
      final mech = ScramSha1Mechanism(random: _SeededRandom(nonceBytes));
      final creds = SaslCredentials(username: 'user', password: 'pencil');
      mech.response(creds);
      mech.challenge('r=${clientNonce}SRV,s=${base64.encode([1])},i=10');
      mech.response(creds);
      expect(() => mech.challenge('w=foo'), throwsA(isA<StateError>()));
    });

    test('server-nonce not extending client-nonce throws StateError', () {
      final mech = ScramSha1Mechanism(
        random: _SeededRandom(List<int>.filled(18, 1)),
      );
      final creds = SaslCredentials(username: 'user', password: 'pencil');
      mech.response(creds);
      mech.challenge('r=COMPLETELY_DIFFERENT,s=${base64.encode([1])},i=10');
      expect(() => mech.response(creds), throwsA(isA<StateError>()));
    });
  });

  group('SCRAM-SHA-256 parity', () {
    test('end-to-end client ↔ server round trip succeeds', () {
      final nonceBytes = List<int>.filled(18, 0x10);
      final clientNonce = base64.encode(nonceBytes);
      final mech = ScramSha256Mechanism(random: _SeededRandom(nonceBytes));
      final creds = SaslCredentials(username: 'bob', password: 'hunter2');

      final ex = ScramServerExchange(
        algo: scramSha256Algo,
        serverNonce: 'SRV256',
        salt: utf8.encode('saltsaltsalt'),
        iterationCount: 4096,
        lookupPassword: (u) => u == 'bob' ? 'hunter2' : null,
      );

      final cf = mech.response(creds)!;
      expect(cf, 'n,,n=bob,r=$clientNonce');
      final sf = ex.handleClientFirst(cf);
      mech.challenge(sf);
      final cfin = mech.response(creds)!;
      final sfin = ex.handleClientFinal(cfin);
      mech.challenge(sfin);
      expect(mech.response(creds), isNull);
      expect(ex.username, 'bob');
    });
  });
}
