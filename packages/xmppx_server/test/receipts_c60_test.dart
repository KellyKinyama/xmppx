// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C60: XEP-0184 Message Delivery Receipts routing audit. The server
// advertises urn:xmpp:receipts, transparently relays <request/> on a
// 1:1 chat, transparently relays the body-less <received id=.../>
// acknowledgement, preserves <request/> in carbon copies forked to
// the sender's other resources, and preserves <request/> on offline
// store + replay.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0184 receipts (C60)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> bind(String jid, String pw, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<T> waitFor<T>(
      Client c,
      T? Function(Element s) match, {
      Duration timeout = const Duration(seconds: 3),
    }) {
      final completer = Completer<T>();
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is! Element) return;
        final v = match(e);
        if (v != null && !completer.isCompleted) completer.complete(v);
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    test('server disco#info advertises urn:xmpp:receipts', () async {
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final res = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final feats = res
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((f) => f.attrs['var']);
      expect(feats, contains(nsReceipts));
    });

    test('<request/> on a 1:1 chat reaches the recipient unchanged',
        () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.getChildText('body') != 'hi') return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat', 'id': 'msg-1'},
      );
      m.c('body').t('hi');
      m.c('request', {'xmlns': nsReceipts});
      await alice.send(m);
      final delivered = await got;
      expect(delivered.getChild('request', nsReceipts), isNotNull);
    });

    test('body-less <received/> acknowledgement is routed to sender',
        () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      await alice.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final got = waitFor<Element>(alice, (s) {
        if (s.name != 'message') return null;
        final r = s.getChild('received', nsReceipts);
        if (r == null) return null;
        return s;
      });
      final ack = Element(
        'message',
        {'to': 'alice@example.com', 'type': 'chat'},
      )..c('received', {'xmlns': nsReceipts, 'id': 'msg-1'});
      await bob.send(ack);
      final delivered = await got;
      expect(
        delivered.getChild('received', nsReceipts)!.attrs['id'],
        'msg-1',
      );
      expect(delivered.getChildText('body'), isNull);
    });

    test('carbons fork preserves <request/> to sender\'s other resource',
        () async {
      final alicePhone =
          await bind('alice@example.com', 's', resource: 'phone');
      final aliceLaptop =
          await bind('alice@example.com', 's', resource: 'laptop');
      final bob = await bind('bob@example.com', 's');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Enable carbons on the laptop.
      final enableIq = Element('iq', {'type': 'set'})
        ..c('enable', {'xmlns': nsCarbons2});
      await aliceLaptop.iqCaller
          .request(enableIq)
          .timeout(const Duration(seconds: 3));

      final carbon = waitFor<Element>(aliceLaptop, (s) {
        if (s.name != 'message') return null;
        final sent = s.getChild('sent', nsCarbons2);
        if (sent == null) return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat', 'id': 'msg-c'},
      );
      m.c('body').t('hi');
      m.c('request', {'xmlns': nsReceipts});
      await alicePhone.send(m);

      final wrap = await carbon;
      final fwd = wrap
          .getChild('sent', nsCarbons2)!
          .getChild('forwarded', nsForward)!;
      final inner = fwd.getChild('message');
      expect(inner, isNotNull);
      expect(inner!.getChild('request', nsReceipts), isNotNull);
    });

    test('<request/> survives offline-store enqueue + replay', () async {
      final alice = await bind('alice@example.com', 's');
      // Send to bob while bob is OFFLINE.
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat', 'id': 'msg-off'},
      );
      m.c('body').t('queued');
      m.c('request', {'xmlns': nsReceipts});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Bob now comes online and drains his queue after initial presence.
      final bob = await bind('bob@example.com', 's');
      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.getChildText('body') != 'queued') return null;
        return s;
      });
      await bob.send(Element('presence'));
      final delivered = await got;
      expect(delivered.getChild('request', nsReceipts), isNotNull);
      expect(delivered.attrs['id'], 'msg-off');
    });
  });
}
