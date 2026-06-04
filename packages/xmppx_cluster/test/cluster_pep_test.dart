// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Cross-node PEP fan-out via ClusterNode.
//
// Two Server nodes share UserStore + RosterStore + PepStore (the
// shape any real DB-backed cluster takes) and connect over the
// xmppx_cluster transport. A PEP publish on node A must reach a
// subscriber bound to node B as a `<message type=headline>` event.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_cluster/xmppx_cluster.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'cluster.test';
const _secret = 'shared-cluster-secret';
const String _nsTune = 'http://jabber.org/protocol/tune';

Future<void> _waitFor(
  bool Function() pred, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (pred()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw TimeoutException('predicate did not become true within $timeout');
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
  return completer.future.timeout(
    timeout,
    onTimeout: () {
      c.events.off('stanza', handler);
      throw TimeoutException('no matching stanza');
    },
  );
}

void main() {
  group('ClusterNode cross-node PEP fan-out', () {
    late Server sA;
    late Server sB;
    late ClusterNode nA;
    late ClusterNode nB;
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

      sA = Server(
        domain: _domain,
        userStore: users,
        rosterStore: roster,
        pepStore: pep,
      );
      await sA.listen(host: '127.0.0.1', port: 0);

      sB = Server(
        domain: _domain,
        userStore: users,
        rosterStore: roster,
        pepStore: pep,
      );
      await sB.listen(host: '127.0.0.1', port: 0);

      // Bring up B first with no peers, then A dials B.
      nB = ClusterNode(
        server: sB,
        nodeId: 'B',
        listenHost: '127.0.0.1',
        listenPort: 0,
        peers: const [],
        sharedSecret: _secret,
        dialRetry: const Duration(milliseconds: 80),
      );
      await nB.start();

      nA = ClusterNode(
        server: sA,
        nodeId: 'A',
        listenHost: '127.0.0.1',
        listenPort: 0,
        peers: [
          ClusterPeer(nodeId: 'B', host: '127.0.0.1', port: nB.listenBoundPort),
        ],
        sharedSecret: _secret,
        dialRetry: const Duration(milliseconds: 80),
      );
      await nA.start();

      await _waitFor(
        () =>
            nA.connectedPeerIds.contains('B') &&
            nB.connectedPeerIds.contains('A'),
      );

      alice = await Client.tcp(host: '127.0.0.1', port: sA.port);
      bob = await Client.tcp(host: '127.0.0.1', port: sB.port);
      await alice
          .start(jid: parseJid('alice@$_domain'), password: 'p')
          .timeout(const Duration(seconds: 5));
      await bob
          .start(jid: parseJid('bob@$_domain'), password: 'p')
          .timeout(const Duration(seconds: 5));

      // Initial presence so PEP +notify rules fire normally.
      await alice.sendStanza(Element('presence'));
      await bob.sendStanza(Element('presence'));

      await _waitFor(() => nA.hasRemoteBinding('bob@$_domain'));
      await _waitFor(() => nB.hasRemoteBinding('alice@$_domain'));
    });

    tearDown(() async {
      try {
        await alice.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      try {
        await bob.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      await nA.stop();
      await nB.stop();
      await sA.close();
      await sB.close();
    });

    test(
      'alice publishes on A; bob (subscribed, on B) receives event',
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
      },
    );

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
      del.c('pubsub', {'xmlns': nsPubsubOwner}).c('delete', {'node': _nsTune});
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
