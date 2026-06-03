import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0191 blocking command', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<List<Element>> collect(
      Client c, {
      Duration window = const Duration(milliseconds: 300),
      bool Function(Element)? where,
    }) async {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && (where == null || where(e))) out.add(e);
      });
      await Future<void>.delayed(window);
      return out;
    }

    test('blocklist is initially empty', () async {
      final alice = await bind('alice@example.com', 'secret');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('blocklist', {'xmlns': nsBlocking});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final bl = reply.getChild('blocklist', nsBlocking);
      expect(bl, isNotNull);
      expect(bl!.getChildren('item').toList(), isEmpty);
    });

    test('block adds a JID and is observable via blocklist', () async {
      final alice = await bind('alice@example.com', 'secret');
      final blockIq = Element('iq', {'type': 'set', 'to': 'example.com'});
      blockIq.c('block', {'xmlns': nsBlocking}).c('item', {
        'jid': 'bob@example.com',
      });
      await alice.iqCaller.request(blockIq).timeout(const Duration(seconds: 3));

      final getIq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('blocklist', {'xmlns': nsBlocking});
      final reply = await alice.iqCaller
          .request(getIq)
          .timeout(const Duration(seconds: 3));
      final items = reply
          .getChild('blocklist', nsBlocking)!
          .getChildren('item')
          .map((e) => e.attrs['jid'])
          .toList();
      expect(items, ['bob@example.com']);
    });

    test(
      'message from blocked sender bounces with service-unavailable',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        final bob = await bind('bob@example.com', 'hunter2');

        final blockIq = Element('iq', {'type': 'set', 'to': 'example.com'});
        blockIq.c('block', {'xmlns': nsBlocking}).c('item', {
          'jid': 'bob@example.com',
        });
        await alice.iqCaller
            .request(blockIq)
            .timeout(const Duration(seconds: 3));

        final bounces = collect(
          bob,
          where: (e) => e.name == 'message' && e.attrs['type'] == 'error',
        );
        final aliceMail = collect(alice, where: (e) => e.name == 'message');
        final m = Element('message', {
          'to': 'alice@example.com',
          'type': 'chat',
          'id': 'm1',
        })..c('body').t('hi');
        await bob.send(m);
        final got = await bounces;
        final received = await aliceMail;
        expect(received, isEmpty);
        expect(got.length, 1);
        expect(
          got.first.getChild('error')?.getChild('service-unavailable'),
          isNotNull,
        );
      },
    );

    test(
      'outbound message to blocked JID bounces with not-acceptable',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        await bind('bob@example.com', 'hunter2');

        final blockIq = Element('iq', {'type': 'set', 'to': 'example.com'});
        blockIq.c('block', {'xmlns': nsBlocking}).c('item', {
          'jid': 'bob@example.com',
        });
        await alice.iqCaller
            .request(blockIq)
            .timeout(const Duration(seconds: 3));

        final bounces = collect(
          alice,
          where: (e) => e.name == 'message' && e.attrs['type'] == 'error',
        );
        final m = Element('message', {
          'to': 'bob@example.com',
          'type': 'chat',
          'id': 'mo1',
        })..c('body').t('blocked-out');
        await alice.send(m);
        final got = await bounces;
        expect(got.length, 1);
        final err = got.first.getChild('error');
        expect(err?.getChild('not-acceptable'), isNotNull);
        expect(err?.getChild('blocked', nsBlockingErrors), isNotNull);
      },
    );

    test('unblock with no items clears all entries', () async {
      final alice = await bind('alice@example.com', 'secret');

      // Block two JIDs.
      final blockIq = Element('iq', {'type': 'set', 'to': 'example.com'});
      final b = blockIq.c('block', {'xmlns': nsBlocking});
      b.c('item', {'jid': 'bob@example.com'});
      b.c('item', {'jid': 'carol@example.com'});
      await alice.iqCaller.request(blockIq).timeout(const Duration(seconds: 3));

      // Empty <unblock/> clears all.
      final clearIq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('unblock', {'xmlns': nsBlocking});
      await alice.iqCaller.request(clearIq).timeout(const Duration(seconds: 3));

      final getIq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('blocklist', {'xmlns': nsBlocking});
      final reply = await alice.iqCaller
          .request(getIq)
          .timeout(const Duration(seconds: 3));
      expect(
        reply.getChild('blocklist', nsBlocking)!.getChildren('item'),
        isEmpty,
      );
    });
  });
}
