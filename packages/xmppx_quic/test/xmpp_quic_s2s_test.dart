// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39l: inbound s2s over QUIC. `XmppQuicS2sServer.bind(s2sB)` accepts a
// raw QUIC peer, hands it to `S2SManager.acceptChannel` as an
// `S2sChannel`, and the existing dialback parser writes the expected
// `<stream:stream from="b.example" ...>` response back over the same
// QUIC bidi stream. Confirms the S2sChannel abstraction does not break
// inbound s2s when the transport is not a `Socket`.
//
// Outbound s2s over QUIC (the `_OutgoingS2S` + `_verifyOut` paths)
// stays on TCP for now and is a follow-up.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  test('XmppQuicS2sServer accepts QUIC peer and emits stream header from b',
      () async {
    final srvB = Server(
      domain: 'b.example',
      userStore: UserStore.inMemory({'bob': 'p'}),
    );
    addTearDown(srvB.close);

    final s2sB = S2SManager(server: srvB, secret: 'secret-of-b');
    addTearDown(s2sB.close);

    final quicS2s = await XmppQuicS2sServer.bind(s2sB, port: 0);
    addTearDown(quicS2s.close);

    final clientSock = await XmppQuicClientSocket.connect(
      '127.0.0.1',
      quicS2s.port,
      alpn: 'xmpp-server',
      sniHostname: 'localhost',
    );
    addTearDown(clientSock.close);

    final clientT = QuicTransport.fromClient(clientSock);
    addTearDown(clientT.close);

    final received = <int>[];
    final sub = clientT.incoming.listen(received.addAll);
    addTearDown(sub.cancel);

    const hdr = '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:server" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'xmlns:db="jabber:server:dialback" '
        'from="a.example" to="b.example" version="1.0">';
    await clientT.add(utf8.encode(hdr));

    await _waitFor(() {
      try {
        return utf8.decode(received, allowMalformed: true)
            .contains('from="b.example"');
      } catch (_) {
        return false;
      }
    });

    final reply = utf8.decode(received, allowMalformed: true);
    expect(reply, contains('<stream:stream'));
    expect(reply, contains('from="b.example"'));
    expect(reply, contains('to="a.example"'));
    expect(reply, contains('xmlns:db="jabber:server:dialback"'));
  });
}

Future<void> _waitFor(bool Function() pred,
    {Duration step = const Duration(milliseconds: 10), int max = 500}) async {
  for (var i = 0; i < max; i++) {
    if (pred()) return;
    await Future<void>.delayed(step);
  }
  throw TimeoutException('predicate never became true');
}
