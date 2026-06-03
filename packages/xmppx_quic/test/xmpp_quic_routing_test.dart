// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39h: Two QUIC clients connect through a single XmppQuicServer-wrapped
// `xmppx_server.Server` and route a `<message/>` between them — proving
// QUIC c2s works for multi-peer routing, not just the one-client case
// covered by C39g.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  test('QUIC client -> server -> QUIC client routes a message', () async {
    final server = Server(
      domain: 'example.com',
      userStore:
          UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
    );
    final listener = await XmppQuicServer.bind(server, port: 0);
    addTearDown(() async {
      await listener.close();
      await server.close();
    });

    final alice = await XmppQuicClient.connect(
      host: '127.0.0.1',
      port: listener.port,
      sniHostname: 'localhost',
      resource: 'phone',
    );
    addTearDown(
      () => alice.stop(timeout: const Duration(milliseconds: 200)),
    );
    final aliceJid = await alice
        .start(jid: parseJid('alice@example.com'), password: 'secret')
        .timeout(const Duration(seconds: 10));
    expect(aliceJid.resource, 'phone');

    final bob = await XmppQuicClient.connect(
      host: '127.0.0.1',
      port: listener.port,
      sniHostname: 'localhost',
      resource: 'laptop',
    );
    addTearDown(
      () => bob.stop(timeout: const Duration(milliseconds: 200)),
    );
    final bobJid = await bob
        .start(jid: parseJid('bob@example.com'), password: 'hunter2')
        .timeout(const Duration(seconds: 10));
    expect(bobJid.toString(), 'bob@example.com/laptop');

    final got = Completer<Element>();
    bob.events.on('stanza', (Object? e, [Object? _]) {
      if (e is Element && e.name == 'message' && !got.isCompleted) {
        got.complete(e);
      }
    });

    final msg = Element('message', {'to': 'bob@example.com', 'type': 'chat'});
    msg.c('body').t('hello from alice');
    await alice.send(msg);

    final received = await got.future.timeout(const Duration(seconds: 5));
    expect(received.attrs['from'], 'alice@example.com/phone');
    expect(received.attrs['to'], 'bob@example.com');
    expect(received.getChildText('body'), 'hello from alice');
    expect(server.sessions.length, 2);
  });
}
