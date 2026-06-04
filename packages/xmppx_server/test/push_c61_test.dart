// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C61: XEP-0357 push notifications stub. The server advertises
// urn:xmpp:push:0 on its disco#info, accepts <enable jid=.. node=../>
// and <disable jid=.. [node=..]/> IQs from authenticated clients,
// maintains a per-bareJid registry of (service, node) bindings, and
// fires `events.emit('push', ...)` plus the `onPushNotification`
// callback once per binding when a message is enqueued offline.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;

void main() {
  group('XEP-0357 push notifications (C61)', () {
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

    Future<Element> enableIq(
      Client c, {
      required String service,
      required String node,
    }) async {
      final iq = Element('iq', {'type': 'set'})
        ..c('enable', {'xmlns': nsPush, 'jid': service, 'node': node});
      return c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
    }

    test('server disco#info advertises urn:xmpp:push:0', () async {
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
      expect(feats, contains(nsPush));
    });

    test('<enable jid node/> returns result and registers binding',
        () async {
      final alice = await bind('alice@example.com', 's');
      final res = await enableIq(
        alice,
        service: 'push.example.com',
        node: 'mobile-abc',
      );
      expect(res.attrs['type'], 'result');

      final bindings = server.pushBindings('alice@example.com');
      expect(bindings, hasLength(1));
      expect(bindings.first.service, 'push.example.com');
      expect(bindings.first.node, 'mobile-abc');
    });

    test('<enable/> missing jid yields bad-request', () async {
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'set'})
        ..c('enable', {'xmlns': nsPush, 'node': 'n1'});
      Object? caught;
      try {
        await alice.iqCaller
            .request(iq)
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<StanzaError>());
      expect((caught! as StanzaError).condition, 'bad-request');
    });

    test('<disable jid node/> removes a specific binding', () async {
      final alice = await bind('alice@example.com', 's');
      await enableIq(alice, service: 'p1.example.com', node: 'n1');
      await enableIq(alice, service: 'p1.example.com', node: 'n2');
      expect(server.pushBindings('alice@example.com'), hasLength(2));

      final iq = Element('iq', {'type': 'set'})
        ..c('disable', {'xmlns': nsPush, 'jid': 'p1.example.com', 'node': 'n1'});
      final res = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      expect(res.attrs['type'], 'result');
      final remaining = server.pushBindings('alice@example.com');
      expect(remaining, hasLength(1));
      expect(remaining.first.node, 'n2');
    });

    test('<disable jid/> with no node removes all bindings for that service',
        () async {
      final alice = await bind('alice@example.com', 's');
      await enableIq(alice, service: 'p1.example.com', node: 'n1');
      await enableIq(alice, service: 'p1.example.com', node: 'n2');
      await enableIq(alice, service: 'p2.example.com', node: 'n3');

      final iq = Element('iq', {'type': 'set'})
        ..c('disable', {'xmlns': nsPush, 'jid': 'p1.example.com'});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));

      final remaining = server.pushBindings('alice@example.com');
      expect(remaining, hasLength(1));
      expect(remaining.first.service, 'p2.example.com');
    });

    test('offline message fires push event per registered binding',
        () async {
      // Bob registers two push bindings, then disconnects.
      final bob1 = await bind('bob@example.com', 's', resource: 'phone');
      await enableIq(bob1, service: 'push.example.com', node: 'apns-1');
      await enableIq(bob1, service: 'push.example.com', node: 'fcm-1');
      await bob1.stop(timeout: const Duration(milliseconds: 500));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final pushes = <Map<String, Object?>>[];
      final pushCb = <PushBinding>[];
      server.events.on('push', (Object? e, [Object? _]) {
        if (e is Map) pushes.add(e.cast<String, Object?>());
      });
      server.onPushNotification = (userBare, binding, _) {
        pushCb.add(binding);
      };

      final alice = await bind('alice@example.com', 's');
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('body').t('ping');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(pushes, hasLength(2));
      expect(
        pushes.map((p) => p['node']).toSet(),
        {'apns-1', 'fcm-1'},
      );
      expect(pushes.every((p) => p['recipient'] == 'bob@example.com'), isTrue);
      expect(pushCb.map((b) => b.node).toSet(), {'apns-1', 'fcm-1'});
    });
  });
}
