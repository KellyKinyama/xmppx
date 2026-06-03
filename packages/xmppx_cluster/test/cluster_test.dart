// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Two-node cluster tests: presence gossip + cross-node message routing.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_cluster/xmppx_cluster.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'cluster.test';
const _secret = 'shared-cluster-secret';

Future<Server> _bootServer() async {
  final s = Server(
    domain: _domain,
    userStore: UserStore.inMemory({
      'alice': 'pw',
      'bob': 'pw',
      'eve': 'pw',
    }),
  );
  await s.listen(host: '127.0.0.1', port: 0);
  return s;
}

ClusterNode _node(
  String id,
  Server server, {
  required List<ClusterPeer> peers,
  String secret = _secret,
}) =>
    ClusterNode(
      server: server,
      nodeId: id,
      listenHost: '127.0.0.1',
      listenPort: 0,
      peers: peers,
      sharedSecret: secret,
      dialRetry: const Duration(milliseconds: 80),
    );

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

Future<Client> _bind(Server server, String jid, String pw) async {
  final c = await Client.tcp(host: '127.0.0.1', port: server.port);
  await c
      .start(jid: parseJid(jid), password: pw)
      .timeout(const Duration(seconds: 5));
  return c;
}

void main() {
  group('ClusterNode (2-node)', () {
    late Server sA;
    late Server sB;
    late ClusterNode nA;
    late ClusterNode nB;

    setUp(() async {
      sA = await _bootServer();
      sB = await _bootServer();
      // Start B first with no peers so we can learn its port.
      nB = _node('B', sB, peers: const []);
      await nB.start();
      // A dials B.
      nA = _node('A', sA, peers: [
        ClusterPeer(
          nodeId: 'B',
          host: '127.0.0.1',
          port: nB.listenBoundPort,
        ),
      ]);
      await nA.start();
      await _waitFor(
        () => nA.connectedPeerIds.contains('B') &&
            nB.connectedPeerIds.contains('A'),
      );
    });

    tearDown(() async {
      await nA.stop();
      await nB.stop();
      await sA.close();
      await sB.close();
    });

    test('hello handshake links both nodes', () {
      expect(nA.connectedPeerIds, contains('B'));
      expect(nB.connectedPeerIds, contains('A'));
    });

    test('presence gossip on bind/unbind', () async {
      final alice = await _bind(sA, 'alice@$_domain/a1', 'pw');
      await _waitFor(() => nB.hasRemoteBinding('alice@$_domain'));
      expect(nB.hasRemoteBinding('alice@$_domain'), isTrue);

      await alice.stop();
      await _waitFor(() => !nB.hasRemoteBinding('alice@$_domain'));
      expect(nB.hasRemoteBinding('alice@$_domain'), isFalse);
    });

    test('cross-node message: alice on A → bob on B', () async {
      final alice = await _bind(sA, 'alice@$_domain/a1', 'pw');
      final bob = await _bind(sB, 'bob@$_domain/b1', 'pw');
      await _waitFor(
        () =>
            nA.hasRemoteBinding('bob@$_domain') &&
            nB.hasRemoteBinding('alice@$_domain'),
      );

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final msg = Element('message', {
        'type': 'chat',
        'to': 'bob@$_domain',
        'id': 'x1',
      });
      msg.c('body').t('hello across the cluster');
      sA.inject(msg, parseJid('alice@$_domain/a1'));

      final m = await got.future.timeout(const Duration(seconds: 3));
      expect(m.getChildText('body'), 'hello across the cluster');
      expect(m.attrs['from'], 'alice@$_domain/a1');

      await alice.stop();
      await bob.stop();
    });

    test('cross-node message: bob on B → alice on A', () async {
      final alice = await _bind(sA, 'alice@$_domain/a1', 'pw');
      final bob = await _bind(sB, 'bob@$_domain/b1', 'pw');
      await _waitFor(
        () =>
            nA.hasRemoteBinding('bob@$_domain') &&
            nB.hasRemoteBinding('alice@$_domain'),
      );

      final got = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final msg = Element('message', {
        'type': 'chat',
        'to': 'alice@$_domain',
        'id': 'x2',
      });
      msg.c('body').t('hi back');
      sB.inject(msg, parseJid('bob@$_domain/b1'));

      final m = await got.future.timeout(const Duration(seconds: 3));
      expect(m.getChildText('body'), 'hi back');

      await alice.stop();
      await bob.stop();
    });

    test('hello with wrong secret is rejected', () async {
      final sC = await _bootServer();
      final nC = _node(
        'C',
        sC,
        peers: [
          ClusterPeer(
            nodeId: 'B',
            host: '127.0.0.1',
            port: nB.listenBoundPort,
          ),
        ],
        secret: 'WRONG',
      );
      await nC.start();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(nB.connectedPeerIds, isNot(contains('C')));
      expect(nC.connectedPeerIds, isNot(contains('B')));
      await nC.stop();
      await sC.close();
    });
  });
}
