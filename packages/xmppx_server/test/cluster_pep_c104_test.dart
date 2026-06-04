// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C104: cross-node PEP fan-out via TcpClusterRouter.
//
// Two Server nodes share UserStore + RosterStore + PepStore (the
// shape any real DB-backed cluster takes) and connect over the
// C101 cluster transport. A PEP publish on node A must reach a
// subscriber bound to node B as a `<message type=headline>` event.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'example.com';
const String _nsTune = 'http://jabber.org/protocol/tune';

Future<void> _waitFor(bool Function() cond, {int tries = 60}) async {
  for (var i = 0; i < tries; i++) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(cond(), isTrue, reason: 'condition never became true');
}

Future<Element> _waitForMsg(
  Client c,
  bool Function(Element) pred, {
  Duration timeout = const Duration(seconds: 5),
}) {
  final completer = Completer<Element>();
  late void Function(Object?, [Object?]) handler;
  handler = (Object? raw, [Object? _]) {
    if (raw is Element && !completer.isCompleted && pred(raw)) {
      completer.complete(raw);
      c.events.off('stanza', handler);
    }
  };
  c.events.on('stanza', handler);
  return completer.future.timeout(timeout, onTimeout: () {
    c.events.off('stanza', handler);
    throw TimeoutException('no matching stanza');
  });
}

void main() {
  group('xmppx C104 cross-node PEP fan-out', () {
    late Server sA;
    late Server sB;
    late TcpClusterRouter cA;
    late TcpClusterRouter cB;
    late Client alice;
    late Client bob;

    setUp(() async {
      // Single backing store shared by both nodes — the analogue of a
      // SQL/Redis-backed UserStore/RosterStore/PepStore in production.
      final users = UserStore.inMemory({'alice': 'p', 'bob': 'p'});
      final roster = RosterStore.inMemory();
      final pep = PepStore.inMemory();
      roster.put(
        'alice@$_domain',
        RosterItem(
          jid: parseJid('bob@$_domain'),
          subscription: Subscription.both,
        ),
      );
      roster.put(
        'bob@$_domain',
        RosterItem(
          jid: parseJid('alice@$_domain'),
          subscription: Subscription.both,
        ),
      );

      cA = TcpClusterRouter(
        nodeId: 'A',
        bindAddress: '127.0.0.1',
        bindPort: 0,
        seeds: const [],
      );
      sA = Server(
        domain: _domain,
        userStore: users,
        rosterStore: roster,
        pepStore: pep,
        clusterRouter: cA,
      );
      await sA.listen(host: '127.0.0.1', port: 0);
      await cA.start(sA);

      cB = TcpClusterRouter(
        nodeId: 'B',
        bindAddress: '127.0.0.1',
        bindPort: 0,
        seeds: [('127.0.0.1', cA.boundPort)],
      );
      sB = Server(
        domain: _domain,
        userStore: users,
        rosterStore: roster,
        pepStore: pep,
        clusterRouter: cB,
      );
      await sB.listen(host: '127.0.0.1', port: 0);
      await cB.start(sB);

      await _waitFor(() => cA.peerCount > 0 && cB.peerCount > 0);

      alice = await Client.tcp(host: '127.0.0.1', port: sA.port);
      bob = await Client.tcp(host: '127.0.0.1', port: sB.port);
      await alice
          .start(jid: parseJid('alice@$_domain'), password: 'p')
          .timeout(const Duration(seconds: 5));
      await bob
          .start(jid: parseJid('bob@$_domain'), password: 'p')
          .timeout(const Duration(seconds: 5));

      // initial presence so PEP +notify rules fire normally
      await alice.sendStanza(Element('presence'));
      await bob.sendStanza(Element('presence'));

      // wait for B's bob binding to gossip to A
      await _waitFor(() => cA.hasRemoteBinding('bob@$_domain'));
      await _waitFor(() => cB.hasRemoteBinding('alice@$_domain'));
    });

    tearDown(() async {
      try {
        await alice.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      try {
        await bob.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      await cA.close();
      await cB.close();
      await sA.close();
      await sB.close();
    });

    test('alice publishes on A; bob (subscribed, on B) receives event',
        () async {
      final notify = _waitForMsg(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'alice@$_domain' &&
            e.getChild('event', nsPubsubEvent) != null,
      );

      final pub = Element('iq', {'type': 'set', 'id': 'p1'});
      pub
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': _nsTune})
          .c('item', {'id': 'current'})
          .c('tune', {'xmlns': _nsTune})
          .c('title')
          .t('Cluster Anthem');
      final reply = await alice.iqCaller
          .request(pub)
          .timeout(const Duration(seconds: 3));
      expect(reply.attrs['type'], 'result');

      final msg = await notify;
      final event = msg.getChild('event', nsPubsubEvent)!;
      final items = event.getChild('items')!;
      expect(items.attrs['node'], _nsTune);
      final item = items.getChild('item')!;
      expect(item.attrs['id'], 'current');
      expect(
        item.getChild('tune', _nsTune)!.getChildText('title'),
        'Cluster Anthem',
      );
    });

    test('alice retracts node on A; bob on B receives <delete>', () async {
      // First publish so something exists to delete.
      final pub = Element('iq', {'type': 'set', 'id': 'p1'});
      pub
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': _nsTune})
          .c('item', {'id': 'x'})
          .c('tune', {'xmlns': _nsTune});
      await alice.iqCaller.request(pub).timeout(const Duration(seconds: 3));

      // Wait for the publish notification so we don't race it.
      await _waitForMsg(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'alice@$_domain' &&
            e.getChild('event', nsPubsubEvent)?.getChild('items') != null,
      );

      final deleted = _waitForMsg(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'alice@$_domain' &&
            e.getChild('event', nsPubsubEvent)?.getChild('delete') != null,
      );

      final del = Element('iq', {'type': 'set', 'id': 'd1'});
      del
          .c('pubsub', {'xmlns': nsPubsubOwner})
          .c('delete', {'node': _nsTune});
      final reply = await alice.iqCaller
          .request(del)
          .timeout(const Duration(seconds: 3));
      expect(reply.attrs['type'], 'result');

      final msg = await deleted;
      final ev = msg.getChild('event', nsPubsubEvent)!;
      expect(ev.getChild('delete')!.attrs['node'], _nsTune);
    });
  });
}
