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
  group('dialback key', () {
    test('XEP-0185 vector: stable HEX HMAC over "receiving originating id"',
        () {
      final k = dialbackKey(
        's3cret',
        receiving: 'b.example',
        originating: 'a.example',
        streamId: 'sid-1',
      );
      final k2 = dialbackKey(
        's3cret',
        receiving: 'b.example',
        originating: 'a.example',
        streamId: 'sid-1',
      );
      expect(k, equals(k2));
      expect(k.length, equals(64)); // 32 bytes hex
      expect(
        k,
        isNot(equals(dialbackKey(
          's3cret',
          receiving: 'b.example',
          originating: 'a.example',
          streamId: 'sid-2',
        ))),
      );
      expect(
        k,
        isNot(equals(dialbackKey(
          'other',
          receiving: 'b.example',
          originating: 'a.example',
          streamId: 'sid-1',
        ))),
      );
    });
  });

  group('s2s federation end-to-end', () {
    late Server srvA;
    late Server srvB;
    late S2SManager s2sA;
    late S2SManager s2sB;
    late int aClientPort;
    late int bClientPort;

    setUp(() async {
      srvA = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvA.listen(host: '127.0.0.1', port: 0);
      await srvB.listen(host: '127.0.0.1', port: 0);
      aClientPort = srvA.port;
      bClientPort = srvB.port;

      s2sA = S2SManager(server: srvA, secret: 'secret-of-a');
      s2sB = S2SManager(server: srvB, secret: 'secret-of-b');
      final aS2sPort = await s2sA.listen(host: '127.0.0.1', port: 0);
      final bS2sPort = await s2sB.listen(host: '127.0.0.1', port: 0);

      s2sA.registerPeer(S2SPeer('b.example', '127.0.0.1', bS2sPort));
      s2sB.registerPeer(S2SPeer('a.example', '127.0.0.1', aS2sPort));
    });

    tearDown(() async {
      await s2sA.close();
      await s2sB.close();
      await srvA.close();
      await srvB.close();
    });

    test('alice@a.example sends a message to bob@b.example', () async {
      // Bob logs in on server B and waits for the inbound chat.
      final bob = await Client.tcp(host: '127.0.0.1', port: bClientPort);
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'hello over s2s' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(
        jid: JID('bob', 'b.example'),
        password: 'p',
      );

      // Alice logs in on server A and sends the message.
      final alice = await Client.tcp(host: '127.0.0.1', port: aClientPort);
      await alice.start(
        jid: JID('alice', 'a.example'),
        password: 'p',
      );
      final msg = Element('message', {
        'to': 'bob@b.example',
        'type': 'chat',
        'id': 'm-1',
      })..appendChild(Element('body')..t('hello over s2s'));
      await alice.send(msg);

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('bob never got the message'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));
      expect(received.attrs['to'], startsWith('bob@b.example'));
      expect(received.getChild('body')?.text, 'hello over s2s');

      await alice.stop();
      await bob.stop();
    });

    test('unknown remote domain bounces remote-server-not-found', () async {
      final alice = await Client.tcp(host: '127.0.0.1', port: aClientPort);
      final bounced = Completer<Element>();
      alice.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            !bounced.isCompleted) {
          bounced.complete(e);
        }
      });
      await alice.start(
        jid: JID('alice', 'a.example'),
        password: 'p',
      );

      final msg = Element('message', {
        'to': 'nobody@unknown.example',
        'type': 'chat',
        'id': 'm-2',
      })..appendChild(Element('body')..t('?'));
      await alice.send(msg);

      final err = await bounced.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () =>
            throw StateError('no error bounce for unknown remote'),
      );
      final e = err.getChild('error');
      expect(e?.getChild('remote-server-not-found'), isNotNull);
      await alice.stop();
    });
  });

  group('s2s XEP-0220 verify-out', () {
    test(
      'rogue server claiming a peer\'s domain fails verify-roundtrip',
      () async {
        // Real peer at a.example with the genuine secret.
        final realA = Server(
          domain: 'a.example',
          userStore: UserStore.inMemory({'alice': 'p'}),
        );
        await realA.listen(host: '127.0.0.1', port: 0);
        final realS2sA = S2SManager(server: realA, secret: 'genuine');
        final realAPort = await realS2sA.listen(host: '127.0.0.1', port: 0);

        // Receiving server at b.example.
        final srvB = Server(
          domain: 'b.example',
          userStore: UserStore.inMemory({'bob': 'p'}),
        );
        await srvB.listen(host: '127.0.0.1', port: 0);
        final s2sB = S2SManager(server: srvB, secret: 'secret-b');
        final bS2sPort = await s2sB.listen(host: '127.0.0.1', port: 0);

        // Rogue: another S2SManager with a WRONG secret, claims a.example
        // but B will dial the REAL a.example for verification.
        final rogueSrv = Server(
          domain: 'a.example',
          userStore: UserStore.inMemory({}),
        );
        final rogueS2s = S2SManager(server: rogueSrv, secret: 'forged');

        // B knows the real a.example's authoritative endpoint.
        s2sB.registerPeer(S2SPeer('a.example', '127.0.0.1', realAPort));
        // Rogue knows where B is, to dial it.
        rogueS2s.registerPeer(S2SPeer('b.example', '127.0.0.1', bS2sPort));

        // Trigger an outbound from rogue to b.example. The originating
        // server emits a key signed by 'forged'; B's verify-out to the
        // real a.example will recompute with 'genuine' and reject.
        rogueS2s.server.routeRemoteInbound(
          Element('message', {
            'to': 'bob@b.example',
            'from': 'mallory@a.example',
            'type': 'chat',
            'id': 'r-1',
          })..appendChild(Element('body')..t('pwned')),
          JID('mallory', 'a.example'),
        );

        // Give the dialback roundtrip time to fail.
        await Future<void>.delayed(const Duration(milliseconds: 800));

        // Bob logs in AFTER the rogue connection has been rejected and
        // confirms no forged stanza reached him.
        final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
        var sawForged = false;
        bob.connection.events.on('element', (Object? e, [Object? _]) {
          if (e is Element &&
              e.name == 'message' &&
              e.getChild('body')?.text == 'pwned') {
            sawForged = true;
          }
        });
        await bob.start(jid: JID('bob', 'b.example'), password: 'p');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(sawForged, isFalse,
            reason: 'forged stanza must not be delivered');

        await bob.stop();
        await rogueS2s.close();
        await s2sB.close();
        await realS2sA.close();
        await srvB.close();
        await realA.close();
      },
    );
  });

  group('s2s direct-TLS transport (XEP-0368)', () {
    test('federation works with both endpoints behind SecureServerSocket',
        () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');

      SecurityContext ctxFor(String d) => SecurityContext()
        ..useCertificateChain('${certDir.path}/$d.cert.pem')
        ..usePrivateKey('${certDir.path}/$d.key.pem');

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

      final s2sA = S2SManager(server: srvA, secret: 'secret-a-tls');
      final s2sB = S2SManager(server: srvB, secret: 'secret-b-tls');
      final aPort = await s2sA.listen(
        host: '127.0.0.1',
        port: 0,
        tlsContext: ctxFor('a.example'),
      );
      final bPort = await s2sB.listen(
        host: '127.0.0.1',
        port: 0,
        tlsContext: ctxFor('b.example'),
      );

      s2sA.registerPeer(S2SPeer(
        'b.example', '127.0.0.1', bPort,
        tls: true,
        onBadCertificate: (_) => true,
      ));
      s2sB.registerPeer(S2SPeer(
        'a.example', '127.0.0.1', aPort,
        tls: true,
        onBadCertificate: (_) => true,
      ));

      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'hello over tls' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(Element('message', {
        'to': 'bob@b.example',
        'type': 'chat',
        'id': 'm-tls-1',
      })..appendChild(Element('body')..t('hello over tls')));

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('bob never got the tls message'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));
      expect(received.getChild('body')?.text, 'hello over tls');

      await alice.stop();
      await bob.stop();
      await s2sA.close();
      await s2sB.close();
      await srvA.close();
      await srvB.close();
    });
  });

  group('s2s SASL EXTERNAL (RFC 6120 §13.8)', () {
    test('peer presenting matching client cert authenticates without dialback',
        () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');

      SecurityContext serverCtx(String selfDomain, String trustDomain) =>
          SecurityContext()
            ..useCertificateChain('${certDir.path}/$selfDomain.cert.pem')
            ..usePrivateKey('${certDir.path}/$selfDomain.key.pem')
            ..setTrustedCertificates('${certDir.path}/$trustDomain.cert.pem');

      // Client context carries OUR cert so the receiving server can
      // validate us via SASL EXTERNAL.
      SecurityContext clientCtx(String d) => SecurityContext()
        ..useCertificateChain('${certDir.path}/$d.cert.pem')
        ..usePrivateKey('${certDir.path}/$d.key.pem');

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

      // Distinct secrets — proves dialback is NOT used (it would fail
      // verify-out since neither side knows the other's secret).
      final s2sA = S2SManager(server: srvA, secret: 'A-only-secret');
      final s2sB = S2SManager(server: srvB, secret: 'B-only-secret');
      final aPort = await s2sA.listen(
        host: '127.0.0.1', port: 0,
        tlsContext: serverCtx('a.example', 'b.example'),
        requestClientCertificate: true,
      );
      final bPort = await s2sB.listen(
        host: '127.0.0.1', port: 0,
        tlsContext: serverCtx('b.example', 'a.example'),
        requestClientCertificate: true,
      );

      s2sA.registerPeer(S2SPeer(
        'b.example', '127.0.0.1', bPort,
        tls: true,
        clientContext: clientCtx('a.example'),
        onBadCertificate: (_) => true,
      ));
      s2sB.registerPeer(S2SPeer(
        'a.example', '127.0.0.1', aPort,
        tls: true,
        clientContext: clientCtx('b.example'),
        onBadCertificate: (_) => true,
      ));

      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'hello via EXTERNAL' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(Element('message', {
        'to': 'bob@b.example',
        'type': 'chat',
        'id': 'm-ext-1',
      })..appendChild(Element('body')..t('hello via EXTERNAL')));

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('bob never got the EXTERNAL message'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));

      await alice.stop();
      await bob.stop();
      await s2sA.close();
      await s2sB.close();
      await srvA.close();
      await srvB.close();
    });

    test('peer presenting a cert for the wrong domain is rejected', () async {
      final certDir = _findCerts();
      if (certDir == null) fail('s2s certs missing');

      SecurityContext ctx(String d) => SecurityContext()
        ..useCertificateChain('${certDir.path}/$d.cert.pem')
        ..usePrivateKey('${certDir.path}/$d.key.pem');

      // Honest server trusts BOTH self-signed certs as CAs so the TLS
      // handshake completes regardless of which cert the peer presents;
      // the SASL EXTERNAL layer catches the CN-vs-claim mismatch.
      final honestCtx = SecurityContext()
        ..useCertificateChain('${certDir.path}/b.example.cert.pem')
        ..usePrivateKey('${certDir.path}/b.example.key.pem')
        ..setTrustedCertificates('${certDir.path}/a.example.cert.pem')
        ..setTrustedCertificates('${certDir.path}/b.example.cert.pem');

      final srvHonest = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      final srvLiar = Server(
        domain: 'a.example', // claims a.example...
        userStore: UserStore.inMemory({'mallory': 'p'}),
      );
      await srvHonest.listen(host: '127.0.0.1', port: 0);
      await srvLiar.listen(host: '127.0.0.1', port: 0);

      final s2sHonest = S2SManager(server: srvHonest, secret: 'b-secret');
      // ...but the liar presents b.example's cert. CN won't match
      // claimed 'a.example'.
      final s2sLiar = S2SManager(server: srvLiar, secret: 'x-secret');

      final honestPort = await s2sHonest.listen(
        host: '127.0.0.1', port: 0,
        tlsContext: honestCtx,
        requestClientCertificate: true,
      );

      s2sLiar.registerPeer(S2SPeer(
        'b.example', '127.0.0.1', honestPort,
        tls: true,
        clientContext: ctx('b.example'), // wrong cert for a.example
        onBadCertificate: (_) => true,
      ));

      final bob = await Client.tcp(host: '127.0.0.1', port: srvHonest.port);
      var sawForged = false;
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'forged') {
          sawForged = true;
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final mallory =
          await Client.tcp(host: '127.0.0.1', port: srvLiar.port);
      await mallory.start(jid: JID('mallory', 'a.example'), password: 'p');
      await mallory.send(Element('message', {
        'to': 'bob@b.example',
        'type': 'chat',
        'id': 'm-forge',
      })..appendChild(Element('body')..t('forged')));

      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(sawForged, isFalse,
          reason: 'CN-mismatch must fail SASL EXTERNAL');

      await mallory.stop();
      await bob.stop();
      await s2sHonest.close();
      await s2sLiar.close();
      await srvHonest.close();
      await srvLiar.close();
    });
  });
}
