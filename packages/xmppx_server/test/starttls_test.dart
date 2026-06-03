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
  test(
    'client + server STARTTLS upgrade with self-signed cert',
    () async {
      final certDir = _findCerts();
      if (certDir == null) {
        fail('certs/ directory not found');
      }
      final ctx = SecurityContext()
        ..useCertificateChain('${certDir.path}/cert.pem')
        ..usePrivateKey('${certDir.path}/key.pem');

      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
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

      final bound = await client.start(
        jid: parseJid('alice@example.com'),
        password: 'secret',
        service: 'example.com',
        startTls: true,
        onBadCertificate: (_) => true,
      );

      expect(bound.local, 'alice');
      expect(bound.domain, 'example.com');
      expect(client.connection.state, ConnState.online);
      expect(client.connection.transport.isSecure, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 15)),
  );
}
