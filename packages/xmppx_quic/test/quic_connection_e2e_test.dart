// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39e: end-to-end xmppx Connection (the stream FSM that backs
// `xmppx_client.Client`) talking over a real QUIC UDP pair.
// Both sides drive `Connection.open(...)` and observe the peer's
// `<stream:stream>` header arrive as a parsed element.

import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_quic/xmppx_quic.dart';

void main() {
  test('xmppx Connection round-trips <stream:stream> over QuicTransport',
      () async {
    final server = await XmppQuicServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(server.close);

    final sock = await XmppQuicClientSocket.connect('127.0.0.1', server.port);
    addTearDown(sock.close);

    final peer = await server.firstPeer;
    final clientTx = QuicTransport.fromClient(sock);
    final serverTx = QuicTransport.fromServerPeer(peer);
    addTearDown(clientTx.close);
    addTearDown(serverTx.close);

    final clientConn = Connection(transport: clientTx);
    final serverConn = Connection(transport: serverTx);

    // Both sides drive `open()` in parallel: each writes its
    // <stream:stream> header and awaits the peer's.
    final serverOpenFut = serverConn.open(domain: 'example.org');
    final clientOpenFut = clientConn.open(domain: 'example.org');

    final serverRoot = await clientOpenFut
        .timeout(const Duration(seconds: 5));
    await serverOpenFut.timeout(const Duration(seconds: 5));

    expect(serverRoot.name, 'stream:stream');
    expect(serverRoot.attrs['xmlns'], 'jabber:client');
    expect(clientConn.isSecure, isTrue,
        reason: 'QUIC always carries TLS 1.3');
    expect(clientConn.state, ConnState.open);
    expect(serverConn.state, ConnState.open);

    // Bounded graceful shutdown — Connection.disconnect() awaits the
    // peer's </stream:stream>, which would deadlock in a test where the
    // peer also runs its disconnect in a sequential tear-down.
    await clientConn.disconnect(timeout: const Duration(milliseconds: 100));
    await serverConn.disconnect(timeout: const Duration(milliseconds: 100));
  });
}
