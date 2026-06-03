// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39f: `XmppQuicClient.connect(host, port)` returns an
// `xmppx_client.Client` whose Connection is wired through a real UDP
// QUIC pair. Smoke test verifies stream-header round-trip.

import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_quic/xmppx_quic.dart';

void main() {
  test('XmppQuicClient.connect produces a working Client over real QUIC',
      () async {
    final server = await XmppQuicServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(server.close);

    // Drive the dial and server-accept concurrently.
    final clientFut = XmppQuicClient.connect(
      host: '127.0.0.1',
      port: server.port,
      sniHostname: 'localhost',
    );
    final peer = await server.firstPeer;
    final client = await clientFut;
    addTearDown(() async {
      await client.stop(timeout: const Duration(milliseconds: 100));
    });

    // Stand up a server-side Connection on the same QUIC pair.
    final serverTx = QuicTransport.fromServerPeer(peer);
    addTearDown(serverTx.close);
    final serverConn = Connection(transport: serverTx);
    final serverOpen = serverConn.open(domain: 'example.org');

    final clientOpen = client.connection.open(domain: 'example.org');

    final serverRoot = await clientOpen
        .timeout(const Duration(seconds: 5));
    await serverOpen.timeout(const Duration(seconds: 5));

    expect(serverRoot.name, 'stream:stream');
    expect(client.connection.isSecure, isTrue);
    expect(client.connection.state, ConnState.open);

    await serverConn.disconnect(timeout: const Duration(milliseconds: 100));
  });
}
