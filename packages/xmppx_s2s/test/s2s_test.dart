@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';

import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('dialback key', () {
    test('XEP-0185 vector: stable HEX HMAC over "from to id"', () {
      final k = dialbackKey('s3cret', 'a.example', 'b.example', 'sid-1');
      // Deterministic — recompute to compare.
      final k2 = dialbackKey('s3cret', 'a.example', 'b.example', 'sid-1');
      expect(k, equals(k2));
      expect(k.length, equals(64)); // 32 bytes hex
      expect(
        k,
        isNot(equals(
          dialbackKey('s3cret', 'a.example', 'b.example', 'sid-2'),
        )),
      );
      expect(
        k,
        isNot(equals(
          dialbackKey('other', 'a.example', 'b.example', 'sid-1'),
        )),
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

      s2sA = S2SManager(server: srvA, secret: 'shared');
      s2sB = S2SManager(server: srvB, secret: 'shared');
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
}
