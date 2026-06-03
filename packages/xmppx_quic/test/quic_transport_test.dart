// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39d: QuicTransport adapter — drives an xmppx_connection.Transport
// over a real UDP QUIC pair end-to-end.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_quic/xmppx_quic.dart';

void main() {
  group('xmppx_quic C39d QuicTransport', () {
    test('round-trips bytes through xmppx_connection.Transport contract',
        () async {
      final server = await XmppQuicServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);

      final clientSock = await XmppQuicClientSocket.connect(
        '127.0.0.1',
        server.port,
      );
      addTearDown(clientSock.close);

      final peer = await server.firstPeer;
      final serverT = QuicTransport.fromServerPeer(peer);
      final clientT = QuicTransport.fromClient(clientSock);
      addTearDown(serverT.close);
      addTearDown(clientT.close);

      expect(clientT.isSecure, isTrue);
      expect(serverT.isSecure, isTrue);

      final serverGot = <int>[];
      final serverSub = serverT.incoming.listen(serverGot.addAll);
      addTearDown(serverSub.cancel);
      final clientGot = <int>[];
      final clientSub = clientT.incoming.listen(clientGot.addAll);
      addTearDown(clientSub.cancel);

      const open = "<stream:stream to='example.org' version='1.0'>";
      await clientT.add(utf8.encode(open));
      await _waitFor(() => serverGot.isNotEmpty);
      expect(utf8.decode(serverGot), open);

      const reply =
          "<stream:stream from='example.org' id='c2s-001' version='1.0'>";
      await serverT.add(utf8.encode(reply));
      await _waitFor(() => clientGot.isNotEmpty);
      expect(utf8.decode(clientGot), reply);
    });
  });
}

Future<void> _waitFor(bool Function() pred,
    {Duration step = const Duration(milliseconds: 5), int max = 400}) async {
  for (var i = 0; i < max; i++) {
    if (pred()) return;
    await Future<void>.delayed(step);
  }
  throw TimeoutException('predicate never became true');
}
