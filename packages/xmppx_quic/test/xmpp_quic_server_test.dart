// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39g: `XmppQuicServer.bind(server, ...)` plugs an `xmppx_server.Server`
// onto a UDP/QUIC listener. End-to-end: a real Server with an in-memory
// UserStore + an `XmppQuicClient.start(...)` round-trips PLAIN auth and
// resource binding entirely over QUIC.

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  test('XmppQuicServer + XmppQuicClient: PLAIN auth + bind reaches online',
      () async {
    final server = Server(
      domain: 'example.com',
      userStore: UserStore.inMemory({'alice': 'secret'}),
    );
    final quicListener = await XmppQuicServer.bind(server, port: 0);
    addTearDown(() async {
      await quicListener.close();
      await server.close();
    });

    final client = await XmppQuicClient.connect(
      host: '127.0.0.1',
      port: quicListener.port,
      sniHostname: 'localhost',
    );
    addTearDown(
      () => client.stop(timeout: const Duration(milliseconds: 200)),
    );

    final boundJid = await client
        .start(jid: parseJid('alice@example.com'), password: 'secret')
        .timeout(const Duration(seconds: 10));

    expect(boundJid.local, 'alice');
    expect(boundJid.domain, 'example.com');
    expect(boundJid.resource, isNotEmpty);
    expect(client.connection.state.name, 'online');
    expect(server.sessions.length, 1);
  });
}
