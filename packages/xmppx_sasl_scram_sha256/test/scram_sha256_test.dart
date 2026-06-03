import 'dart:convert';
import 'dart:math';

import 'package:test/test.dart';
import 'package:xmppx_sasl/xmppx_sasl.dart';
import 'package:xmppx_sasl_scram_sha1/xmppx_sasl_scram_sha1.dart';
import 'package:xmppx_sasl_scram_sha256/xmppx_sasl_scram_sha256.dart';

void main() {
  group('SCRAM-SHA-256 mechanism (RFC 7677)', () {
    test('name is SCRAM-SHA-256 and clientFirst', () {
      final m = ScramSha256Mechanism();
      expect(m.name, 'SCRAM-SHA-256');
      expect(m.clientFirst, isTrue);
    });

    test('registerScramSha256 advertises the mechanism', () {
      final f = SaslFactory();
      registerScramSha256(f);
      expect(f.names, contains('SCRAM-SHA-256'));
    });

    test('client/server SHA-256 round trip authenticates', () {
      final client = ScramSha256Mechanism(random: Random(42));
      const user = 'alice';
      const pass = 's3cr3t!';

      final clientFirst =
          client.response(SaslCredentials(username: user, password: pass))!;
      expect(clientFirst, startsWith('n,,n=$user,r='));

      final server = ScramServerExchange(
        algo: scramSha256Algo,
        serverNonce: 'srv-nonce-32-bytes-deterministic',
        salt: List<int>.generate(16, (i) => i + 1),
        iterationCount: 4096,
        lookupPassword: (u) => u == user ? pass : null,
      );

      final serverFirst = server.handleClientFirst(clientFirst);
      client.challenge(serverFirst);
      final clientFinal = client.response(
        SaslCredentials(username: user, password: pass),
      )!;
      final serverFinal = server.handleClientFinal(clientFinal);
      expect(serverFinal, startsWith('v='));
      client.challenge(serverFinal);
      expect(
        client.response(SaslCredentials(username: user, password: pass)),
        isNull,
      );
    });

    test('SHA-256 with wrong password yields auth error', () {
      final client = ScramSha256Mechanism(random: Random(7));
      const user = 'bob';
      final clientFirst = client.response(
        SaslCredentials(username: user, password: 'good'),
      )!;
      final server = ScramServerExchange(
        algo: scramSha256Algo,
        serverNonce: 'srv-nonce-deterministic-256-bits',
        salt: utf8.encode('saltsalt12345678'),
        iterationCount: 4096,
        lookupPassword: (u) => u == user ? 'real' : null,
      );
      final serverFirst = server.handleClientFirst(clientFirst);
      client.challenge(serverFirst);
      final clientFinal = client.response(
        SaslCredentials(username: user, password: 'good'),
      )!;
      expect(
        () => server.handleClientFinal(clientFinal),
        throwsA(isA<ScramAuthError>()),
      );
    });

    test('SHA-1 and SHA-256 mechanisms produce different proofs', () {
      // Same user/password, same salt/iterations, same client nonce ⇒
      // SHA-1 and SHA-256 mechanisms must derive different ClientProofs
      // (otherwise the algo wiring is wrong).
      String makeFinal(ScramMechanism m) {
        const user = 'carol';
        const pass = 'pw';
        final cf = m.response(
          SaslCredentials(username: user, password: pass),
        )!;
        // Force a deterministic server-first using the client's nonce.
        final clientNonce = cf.substring(cf.indexOf('r=') + 2);
        const serverFirst = 'r=NONCESERVERX,s=YWJjZGVmZ2hpamtsbW5vcA==,i=4096';
        final fixed = serverFirst.replaceFirst(
          'NONCESERVERX',
          '${clientNonce}APPEND',
        );
        m.challenge(fixed);
        return m.response(
          SaslCredentials(username: user, password: pass),
        )!;
      }

      final a = makeFinal(ScramSha1Mechanism(random: Random(1)));
      final b = makeFinal(ScramSha256Mechanism(random: Random(1)));
      // Strip everything before the proof; the auth message differs only
      // by mechanism-derived ClientProof bytes.
      String proof(String s) => s.substring(s.indexOf(',p=') + 3);
      expect(proof(a), isNot(equals(proof(b))));
    });
  });
}
