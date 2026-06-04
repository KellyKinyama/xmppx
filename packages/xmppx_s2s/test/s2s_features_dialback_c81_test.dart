@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';

Directory? _findCerts() {
  for (final p in const [
    'test/certs',
    'packages/xmppx_s2s/test/certs',
    '../xmppx_s2s/test/certs',
  ]) {
    final d = Directory(p);
    if (d.existsSync()) return d;
  }
  return null;
}

Future<String> _openAndReadFeatures(int port, String fromDomain,
    String toDomain) async {
  final sock = await Socket.connect('127.0.0.1', port);
  final got = StringBuffer();
  final done = Completer<void>();
  sock.listen((b) {
    got.write(utf8.decode(b));
    if (got.toString().contains('</stream:features>')) {
      if (!done.isCompleted) done.complete();
    }
  }, onDone: () {
    if (!done.isCompleted) done.complete();
  }, onError: (_) {
    if (!done.isCompleted) done.complete();
  });
  sock.add(utf8.encode(
    '<?xml version="1.0"?>'
    '<stream:stream xmlns="jabber:server" '
    'xmlns:stream="http://etherx.jabber.org/streams" '
    'xmlns:db="jabber:server:dialback" '
    'from="$fromDomain" to="$toDomain" version="1.0">',
  ));
  await done.future.timeout(const Duration(seconds: 3),
      onTimeout: () => null);
  try { sock.destroy(); } catch (_) {}
  return got.toString();
}

void main() {
  group('XEP-0220 §2.6 inbound stream features', () {
    test('plain inbound (no TLS) advertises <dialback/>', () async {
      final srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      final s2s = S2SManager(server: srv, secret: 's');
      final port = await s2s.listen(host: '127.0.0.1', port: 0);

      final feats = await _openAndReadFeatures(port, 'b.example', 'a.example');
      expect(feats, contains('<stream:features'));
      expect(feats,
          contains('<dialback xmlns="urn:xmpp:features:dialback"/>'));
      expect(feats, isNot(contains('<starttls')));

      await s2s.close();
      await srv.close();
    });

    test('TLS-capable inbound (not required) advertises both starttls and '
        'dialback', () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');
      final srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      final ctx = SecurityContext()
        ..useCertificateChain('${certDir.path}/a.example.cert.pem')
        ..usePrivateKey('${certDir.path}/a.example.key.pem');
      final s2s = S2SManager(
        server: srv,
        secret: 's',
        serverTlsContext: ctx,
      );
      final port = await s2s.listen(host: '127.0.0.1', port: 0);

      final feats = await _openAndReadFeatures(port, 'b.example', 'a.example');
      expect(feats, contains('<starttls'));
      expect(feats,
          contains('<dialback xmlns="urn:xmpp:features:dialback"/>'));

      await s2s.close();
      await srv.close();
    });

    test('requireEncryption=true does NOT offer <dialback/> pre-TLS',
        () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');
      final srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      final ctx = SecurityContext()
        ..useCertificateChain('${certDir.path}/a.example.cert.pem')
        ..usePrivateKey('${certDir.path}/a.example.key.pem');
      final s2s = S2SManager(
        server: srv,
        secret: 's',
        serverTlsContext: ctx,
        requireEncryption: true,
      );
      final port = await s2s.listen(host: '127.0.0.1', port: 0);

      final feats = await _openAndReadFeatures(port, 'b.example', 'a.example');
      expect(feats, contains('<starttls'));
      expect(feats, contains('<required/>'));
      expect(feats,
          isNot(contains('<dialback xmlns="urn:xmpp:features:dialback"/>')));

      await s2s.close();
      await srv.close();
    });
  });
}
