// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39j part 2: `xmppx_reconnect.Reconnect` drives `XmppQuicClient` —
// after a forced transport drop the supervisor dials a fresh QUIC peer
// and reaches `online` again.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_reconnect/xmppx_reconnect.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  test('Reconnect rebuilds an XmppQuicClient after a forced disconnect',
      () async {
    final server = Server(
      domain: 'example.com',
      userStore: UserStore.inMemory({'alice': 'p'}),
    );
    final listener = await XmppQuicServer.bind(server, port: 0);
    addTearDown(() async {
      await listener.close();
      await server.close();
    });
    final port = listener.port;

    final reconnect = Reconnect(
      delay: const Duration(milliseconds: 50),
      connect: () => XmppQuicClient.start(
        host: '127.0.0.1',
        port: port,
        sniHostname: 'localhost',
        jid: parseJid('alice@example.com'),
        password: 'p',
      ),
    );
    addTearDown(reconnect.stop);

    final first = await reconnect.start().timeout(const Duration(seconds: 10));
    expect(first.connection.state.name, 'online');

    Client? reconnected;
    reconnect.events.on('reconnected', (Object? c, [Object? _]) {
      reconnected ??= c as Client;
    });

    await first.connection.disconnect(
      timeout: const Duration(milliseconds: 100),
    );

    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline) && reconnected == null) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(reconnected, isNotNull,
        reason: 'Reconnect should produce a fresh Client over QUIC');
    expect(identical(reconnected, first), isFalse);
    expect(reconnected!.connection.state.name, 'online');
  });
}
