@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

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

void main() {
  group('S2S STARTTLS (RFC 6120 §5)', () {
    test('plain s2s peer streams upgrade via <starttls/> and federate',
        () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');

      SecurityContext serverCtx(String d) => SecurityContext()
        ..useCertificateChain('${certDir.path}/$d.cert.pem')
        ..usePrivateKey('${certDir.path}/$d.key.pem');

      // Trust BOTH self-signed certs as CAs on the client side so the
      // ServerHello chain (from either peer) validates without
      // onBadCertificate. We still pass onBadCertificate as a defence
      // in case of test-host quirks.
      SecurityContext clientCtx() => SecurityContext()
        ..setTrustedCertificates('${certDir.path}/a.example.cert.pem')
        ..setTrustedCertificates('${certDir.path}/b.example.cert.pem');

      bool acceptSelfSigned(X509Certificate _) => true;

      final srvA = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      final srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvA.listen(host: '127.0.0.1', port: 0);
      await srvB.listen(host: '127.0.0.1', port: 0);

      final s2sA = S2SManager(
        server: srvA,
        secret: 'sa',
        serverTlsContext: serverCtx('a.example'),
      );
      final s2sB = S2SManager(
        server: srvB,
        secret: 'sb',
        serverTlsContext: serverCtx('b.example'),
      );
      final aPort = await s2sA.listen(host: '127.0.0.1', port: 0);
      final bPort = await s2sB.listen(host: '127.0.0.1', port: 0);

      // Both sides know each other; the OUTBOUND peer carries a
      // clientContext so STARTTLS is initiated opportunistically.
      s2sA.registerPeer(S2SPeer(
        'b.example',
        '127.0.0.1',
        bPort,
        clientContext: clientCtx(),
        onBadCertificate: acceptSelfSigned,
      ));
      s2sB.registerPeer(S2SPeer(
        'a.example',
        '127.0.0.1',
        aPort,
        clientContext: clientCtx(),
        onBadCertificate: acceptSelfSigned,
      ));

      addTearDown(() async {
        await s2sA.close();
        await s2sB.close();
        await srvA.close();
        await srvB.close();
      });

      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      addTearDown(
        () => bob.stop(timeout: const Duration(milliseconds: 500)),
      );
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'tls-hello' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      addTearDown(
        () => alice.stop(timeout: const Duration(milliseconds: 500)),
      );
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(
        Element('message', {
          'to': 'bob@b.example',
          'type': 'chat',
          'id': 'tls-1',
        })..appendChild(Element('body')..t('tls-hello')),
      );

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            throw StateError('bob never got the message over STARTTLS'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));
      expect(received.getChild('body')?.text, 'tls-hello');
    });

    test('requireEncryption rejects dialback on plain socket', () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');
      final serverCtx = SecurityContext()
        ..useCertificateChain('${certDir.path}/b.example.cert.pem')
        ..usePrivateKey('${certDir.path}/b.example.key.pem');

      final srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvB.listen(host: '127.0.0.1', port: 0);
      final s2sB = S2SManager(
        server: srvB,
        secret: 'sb',
        serverTlsContext: serverCtx,
        requireEncryption: true,
      );
      final bPort = await s2sB.listen(host: '127.0.0.1', port: 0);
      addTearDown(() async {
        await s2sB.close();
        await srvB.close();
      });

      // Connect raw, send a stream header that requests dialback
      // WITHOUT initiating STARTTLS first.
      final s = await Socket.connect('127.0.0.1', bPort);
      addTearDown(s.destroy);
      final buf = StringBuffer();
      final sub = s.listen((b) => buf.write(String.fromCharCodes(b)));
      addTearDown(sub.cancel);
      s.add(
        '<?xml version="1.0"?><stream:stream '
                'xmlns="jabber:server" '
                'xmlns:stream="http://etherx.jabber.org/streams" '
                'xmlns:db="jabber:server:dialback" '
                'from="a.example" to="b.example" version="1.0">'
            .codeUnits,
      );
      // wait for features
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Skip STARTTLS — send dialback directly.
      s.add('<db:result xmlns:db="jabber:server:dialback" '
              'from="a.example" to="b.example">deadbeef</db:result>'
          .codeUnits);

      await Future<void>.delayed(const Duration(milliseconds: 500));
      final transcript = buf.toString();
      expect(transcript, contains('<stream:features'));
      expect(transcript, contains('<starttls'));
      expect(transcript, contains('<required/>'));
      expect(transcript, contains('policy-violation'));
    });

    test('verify-out negotiates STARTTLS against requireEncryption peer',
        () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');

      SecurityContext serverCtx(String d) => SecurityContext()
        ..useCertificateChain('${certDir.path}/$d.cert.pem')
        ..usePrivateKey('${certDir.path}/$d.key.pem');

      SecurityContext clientCtx() => SecurityContext()
        ..setTrustedCertificates('${certDir.path}/a.example.cert.pem')
        ..setTrustedCertificates('${certDir.path}/b.example.cert.pem');

      bool acceptSelfSigned(X509Certificate _) => true;

      final srvA = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      final srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvA.listen(host: '127.0.0.1', port: 0);
      await srvB.listen(host: '127.0.0.1', port: 0);

      // Both sides REQUIRE encryption for inbound dialback. B's
      // verify-out back to A must therefore negotiate STARTTLS before
      // sending <db:verify>, else A rejects it with policy-violation
      // and federation breaks.
      final s2sA = S2SManager(
        server: srvA,
        secret: 'sa',
        serverTlsContext: serverCtx('a.example'),
        requireEncryption: true,
      );
      final s2sB = S2SManager(
        server: srvB,
        secret: 'sb',
        serverTlsContext: serverCtx('b.example'),
        requireEncryption: true,
      );
      final aPort = await s2sA.listen(host: '127.0.0.1', port: 0);
      final bPort = await s2sB.listen(host: '127.0.0.1', port: 0);

      s2sA.registerPeer(S2SPeer(
        'b.example',
        '127.0.0.1',
        bPort,
        clientContext: clientCtx(),
        onBadCertificate: acceptSelfSigned,
      ));
      s2sB.registerPeer(S2SPeer(
        'a.example',
        '127.0.0.1',
        aPort,
        clientContext: clientCtx(),
        onBadCertificate: acceptSelfSigned,
      ));

      addTearDown(() async {
        await s2sA.close();
        await s2sB.close();
        await srvA.close();
        await srvB.close();
      });

      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      addTearDown(
        () => bob.stop(timeout: const Duration(milliseconds: 500)),
      );
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'verify-tls' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      addTearDown(
        () => alice.stop(timeout: const Duration(milliseconds: 500)),
      );
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(
        Element('message', {
          'to': 'bob@b.example',
          'type': 'chat',
          'id': 'vt-1',
        })..appendChild(Element('body')..t('verify-tls')),
      );

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError(
            'bob never got the message — verify-out STARTTLS failed'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));
      expect(received.getChild('body')?.text, 'verify-tls');
    });
  });
}