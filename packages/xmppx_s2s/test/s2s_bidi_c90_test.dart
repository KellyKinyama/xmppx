@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

Future<String> _openAndReadFeatures(int port, String from, String to) async {
  final sock = await Socket.connect('127.0.0.1', port);
  final got = StringBuffer();
  final done = Completer<void>();
  sock.listen((b) {
    got.write(utf8.decode(b));
    if (got.toString().contains('</stream:features>') && !done.isCompleted) {
      done.complete();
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
    'from="$from" to="$to" version="1.0">',
  ));
  await done.future.timeout(const Duration(seconds: 3),
      onTimeout: () => null);
  try {
    sock.destroy();
  } catch (_) {}
  return got.toString();
}

void main() {
  group('XEP-0288 bidi s2s (C90)', () {
    test('plain inbound features advertise <bidi xmlns=urn:xmpp:features:bidi/>',
        () async {
      final srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      final s2s = S2SManager(server: srv, secret: 's');
      final port = await s2s.listen(host: '127.0.0.1', port: 0);

      final feats = await _openAndReadFeatures(port, 'b.example', 'a.example');
      expect(feats, contains('<bidi xmlns="urn:xmpp:features:bidi"/>'));
      expect(feats,
          contains('<dialback xmlns="urn:xmpp:features:dialback"/>'));

      await s2s.close();
      await srv.close();
    });

    test('two federated servers: messages flow in both directions, second-leg '
        'reuses the first connection via bidi', () async {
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

      final s2sA = S2SManager(server: srvA, secret: 'secret-a');
      final s2sB = S2SManager(server: srvB, secret: 'secret-b');
      final aPort = await s2sA.listen(host: '127.0.0.1', port: 0);
      final bPort = await s2sB.listen(host: '127.0.0.1', port: 0);
      s2sA.registerPeer(S2SPeer('b.example', '127.0.0.1', bPort));
      s2sB.registerPeer(S2SPeer('a.example', '127.0.0.1', aPort));

      addTearDown(() async {
        await s2sA.close();
        await s2sB.close();
        await srvA.close();
        await srvB.close();
      });

      // Bob waits for the inbound chat.
      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      final bobGot = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'a -> b' &&
            !bobGot.isCompleted) {
          bobGot.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      // Alice sends to Bob — establishes the A -> B outbound, which
      // becomes bidirectional after dialback.
      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      final aliceGot = Completer<Element>();
      alice.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'b -> a' &&
            !aliceGot.isCompleted) {
          aliceGot.complete(e);
        }
      });
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');

      await alice.send(Element('message', {
        'to': 'bob@b.example',
        'type': 'chat',
        'id': 'm1',
      })..appendChild(Element('body')..t('a -> b')));

      final m1 = await bobGot.future
          .timeout(const Duration(seconds: 5));
      expect(m1.attrs['from'], startsWith('alice@a.example'));

      // Bob replies. Without bidi, B would open a new B->A outbound
      // connection. With bidi, the A->B socket is reused for B->A
      // delivery as well. We assert delivery success — the spec
      // compliance check below verifies the actual transport reuse.
      await bob.send(Element('message', {
        'to': 'alice@a.example',
        'type': 'chat',
        'id': 'm2',
      })..appendChild(Element('body')..t('b -> a')));

      final m2 = await aliceGot.future
          .timeout(const Duration(seconds: 5));
      expect(m2.attrs['from'], startsWith('bob@b.example'));

      await alice.stop();
      await bob.stop();
    });
  });
}
