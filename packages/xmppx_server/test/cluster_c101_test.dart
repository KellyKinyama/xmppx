// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C101 TcpClusterRouter: presence gossip + cross-node
// stanza delivery between two in-process Server nodes.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'example.com';

Future<({Server server, TcpClusterRouter cluster})> _node({
  required String nodeId,
  required Map<String, String> users,
  List<(String, int)> seeds = const [],
}) async {
  final cluster = TcpClusterRouter(
    nodeId: nodeId,
    bindAddress: '127.0.0.1',
    bindPort: 0,
    seeds: seeds,
  );
  final server = Server(
    domain: _domain,
    userStore: UserStore.inMemory(Map.of(users)),
    clusterRouter: cluster,
  );
  await server.listen(host: '127.0.0.1', port: 0);
  await cluster.start(server);
  return (server: server, cluster: cluster);
}

Future<void> _waitFor(bool Function() cond, {int tries = 60}) async {
  for (var i = 0; i < tries; i++) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(cond(), isTrue, reason: 'condition never became true');
}

Future<Client> _bind(Server server, String jid, String pw) async {
  final c = await Client.tcp(host: '127.0.0.1', port: server.port);
  await c
      .start(jid: parseJid(jid), password: pw)
      .timeout(const Duration(seconds: 5));
  return c;
}

void main() {
  group('xmppx C101 TcpClusterRouter', () {
    late Server sA;
    late Server sB;
    late TcpClusterRouter cA;
    late TcpClusterRouter cB;

    Future<void> bringUp() async {
      final a = await _node(nodeId: 'A', users: {'alice': 'pw1'});
      sA = a.server;
      cA = a.cluster;
      final b = await _node(
        nodeId: 'B',
        users: {'bob': 'pw2'},
        seeds: [('127.0.0.1', cA.boundPort)],
      );
      sB = b.server;
      cB = b.cluster;
      await _waitFor(() => cA.peerCount > 0 && cB.peerCount > 0);
    }

    tearDown(() async {
      await cA.close();
      await cB.close();
      await sA.close();
      await sB.close();
    });

    test('peers exchange HELLO and converge on peerCount==1', () async {
      await bringUp();
      expect(cA.peerCount, 1);
      expect(cB.peerCount, 1);
    });

    test('local bind on B is gossiped to A as a remote binding', () async {
      await bringUp();
      final bob = await _bind(sB, 'bob@$_domain/r1', 'pw2');

      await _waitFor(() => cA.hasRemoteBinding('bob@$_domain'));
      expect(cA.hasRemoteBinding('bob@$_domain'), isTrue);
      expect(cA.remoteBareJids, contains('bob@$_domain'));

      await bob.stop();
      await _waitFor(() => !cA.hasRemoteBinding('bob@$_domain'));
      expect(cA.hasRemoteBinding('bob@$_domain'), isFalse);
    });

    test('stanza from alice@A to bob@B is forwarded over the cluster',
        () async {
      await bringUp();
      final alice = await _bind(sA, 'alice@$_domain/a1', 'pw1');
      final bob = await _bind(sB, 'bob@$_domain/b1', 'pw2');
      await _waitFor(() => cA.hasRemoteBinding('bob@$_domain'));

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'hello from A' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final msg = Element('message', {
        'type': 'chat',
        'to': 'bob@$_domain',
      });
      msg.c('body').t('hello from A');
      await alice.sendStanza(msg);

      final received = await got.future.timeout(const Duration(seconds: 3));
      expect(received.attrs['from'], startsWith('alice@$_domain/'));

      await alice.stop();
      await bob.stop();
    });

    test('peer disconnect retracts remote bindings', () async {
      await bringUp();
      final bob = await _bind(sB, 'bob@$_domain/r1', 'pw2');
      await _waitFor(() => cA.hasRemoteBinding('bob@$_domain'));

      await cB.close();
      await sB.close();

      await _waitFor(() => cA.peerCount == 0);
      expect(cA.hasRemoteBinding('bob@$_domain'), isFalse);
      await bob.stop();
    });
  });
}
