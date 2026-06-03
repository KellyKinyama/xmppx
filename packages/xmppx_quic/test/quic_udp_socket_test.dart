// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39b smoke: full QUIC handshake over a real loopback UDP socket,
// then an XMPP <stream:stream> open + reply round-trip on bidi 0.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_quic/xmppx_quic.dart';

void main() {
  group('xmppx_quic C39b UDP loopback', () {
    test('handshake completes over RawDatagramSocket with ALPN xmpp-client',
        () async {
      final server = await XmppQuicServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);

      final clientFut = XmppQuicClientSocket.connect(
        '127.0.0.1',
        server.port,
      );
      final client = await clientFut;
      addTearDown(client.close);

      final peer = await server.firstPeer
          .timeout(const Duration(seconds: 5));

      expect(client.driver.handshakeComplete, isTrue);
      expect(peer.driver.handshakeComplete, isTrue);
      expect(client.driver.negotiatedAlpn, 'xmpp-client');
      expect(peer.driver.negotiatedAlpn, 'xmpp-client');
    });

    test('bidi stream 0 carries XMPP open + reply round-trip over UDP',
        () async {
      final server = await XmppQuicServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);

      final client = await XmppQuicClientSocket.connect(
        '127.0.0.1',
        server.port,
      );
      addTearDown(client.close);

      final peer = await server.firstPeer
          .timeout(const Duration(seconds: 5));

      const open =
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams' "
          "to='example.org' version='1.0'>";
      client.stream.writeBytes(utf8.encode(open));
      client.flush();

      final serverGot = await _readWhenReady(peer.stream)
          .timeout(const Duration(seconds: 5));
      expect(utf8.decode(serverGot), open);

      const reply =
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams' "
          "from='example.org' id='c2s-001' version='1.0'>";
      peer.stream.writeBytes(utf8.encode(reply));
      peer.flush();

      final clientGot = await _readWhenReady(client.stream)
          .timeout(const Duration(seconds: 5));
      expect(utf8.decode(clientGot), reply);
    });
  });
}

/// Spin until the wrapper stream reports readable, then drain it.
Future<List<int>> _readWhenReady(XmppQuicStream s) async {
  for (var i = 0; i < 200; i++) {
    if (s.isReadable) return s.readBytes().$1;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  throw TimeoutException('stream never became readable');
}
