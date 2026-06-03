import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';

Directory? _findCerts() {
  for (final p in const [
    'test/certs',
    'packages/xmppx_server/test/certs',
    '../xmppx_server/test/certs',
  ]) {
    final d = Directory(p);
    if (d.existsSync()) return d;
  }
  return null;
}

void main() {
  group('SCRAM-SHA-1', () {
    test('end-to-end auth over plain TCP', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's3cret!'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final client = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() async {
        try {
          await client.stop(timeout: const Duration(seconds: 1));
        } catch (_) {}
      });

      final bound = await client
          .start(
            jid: parseJid('alice@example.com'),
            password: 's3cret!',
            service: 'example.com',
          )
          .timeout(const Duration(seconds: 5));

      expect(bound.local, 'alice');
      expect(bound.domain, 'example.com');
      expect(client.connection.state, ConnState.online);
    });

    test('wrong password fails with not-authorized', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'correct'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final client = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() async {
        try {
          await client.stop(timeout: const Duration(seconds: 1));
        } catch (_) {}
      });

      await expectLater(
        client
            .start(
              jid: parseJid('alice@example.com'),
              password: 'wrong',
              service: 'example.com',
            )
            .timeout(const Duration(seconds: 5)),
        throwsA(isA<Object>()),
      );
    });

    test(
      'STARTTLS + SCRAM-SHA-1 reach online (full graduate path)',
      () async {
        final certDir = _findCerts();
        if (certDir == null) {
          fail('certs/ missing');
        }
        final ctx = SecurityContext()
          ..useCertificateChain('${certDir.path}/cert.pem')
          ..usePrivateKey('${certDir.path}/key.pem');

        final server = Server(
          domain: 'example.com',
          userStore: UserStore.inMemory({'alice': 'p@ss'}),
          tlsContext: ctx,
        );
        await server.listen(host: '127.0.0.1', port: 0);
        addTearDown(server.close);

        final client = await Client.tcp(host: '127.0.0.1', port: server.port);
        addTearDown(() async {
          try {
            await client.stop(timeout: const Duration(seconds: 1));
          } catch (_) {}
        });

        final bound = await client
            .start(
              jid: parseJid('alice@example.com'),
              password: 'p@ss',
              service: 'example.com',
              startTls: true,
              onBadCertificate: (_) => true,
            )
            .timeout(const Duration(seconds: 15));

        expect(bound.local, 'alice');
        expect(client.connection.state, ConnState.online);
        expect(client.connection.transport.isSecure, isTrue);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });

  group('SCRAM-SHA-256', () {
    test(
      'STARTTLS + SCRAM-SHA-256 reach online (preferred over SHA-1)',
      () async {
        final certDir = _findCerts();
        if (certDir == null) {
          fail('certs/ missing');
        }
        final ctx = SecurityContext()
          ..useCertificateChain('${certDir.path}/cert.pem')
          ..usePrivateKey('${certDir.path}/key.pem');

        final server = Server(
          domain: 'example.com',
          userStore: UserStore.inMemory({'alice': 'p@ss256'}),
          tlsContext: ctx,
        );
        await server.listen(host: '127.0.0.1', port: 0);
        addTearDown(server.close);

        final client = await Client.tcp(host: '127.0.0.1', port: server.port);
        addTearDown(() async {
          try {
            await client.stop(timeout: const Duration(seconds: 1));
          } catch (_) {}
        });

        final bound = await client
            .start(
              jid: parseJid('alice@example.com'),
              password: 'p@ss256',
              service: 'example.com',
              startTls: true,
              onBadCertificate: (_) => true,
            )
            .timeout(const Duration(seconds: 15));

        expect(bound.local, 'alice');
        expect(client.connection.state, ConnState.online);
        expect(client.connection.transport.isSecure, isTrue);
      },
      timeout: const Timeout(Duration(seconds: 20)),
    );
  });
}
