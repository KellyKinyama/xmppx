// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39j part 1: XEP-0198 stream-management opt-in works over QUIC. The
// client sets enableStreamManagement; the server's c2s pipeline drives
// `<enable/>` → `<enabled/>` and the client's smEnabled flag flips true.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  test('stream-management (XEP-0198) round-trips over QUIC', () async {
    final server = Server(
      domain: 'example.com',
      userStore: UserStore.inMemory({'alice': 'secret'}),
    );
    final listener = await XmppQuicServer.bind(server, port: 0);
    addTearDown(() async {
      await listener.close();
      await server.close();
    });

    final client = await XmppQuicClient.connect(
      host: '127.0.0.1',
      port: listener.port,
      sniHostname: 'localhost',
    );
    addTearDown(
      () => client.stop(timeout: const Duration(milliseconds: 200)),
    );

    await client
        .start(
          jid: parseJid('alice@example.com'),
          password: 'secret',
          enableStreamManagement: true,
        )
        .timeout(const Duration(seconds: 10));

    // `<enabled/>` arrives asynchronously after bind; poll briefly.
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!client.smEnabled && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(client.smEnabled, isTrue);
  });
}
