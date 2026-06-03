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

    test('server demuxes two concurrent peers by DCID (C39c)', () async {
      final server = await XmppQuicServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);

      final peers = <XmppQuicServerConnection>[];
      final sub = server.incoming.listen(peers.add);
      addTearDown(sub.cancel);

      final c1 = await XmppQuicClientSocket.connect('127.0.0.1', server.port);
      addTearDown(c1.close);
      final c2 = await XmppQuicClientSocket.connect('127.0.0.1', server.port);
      addTearDown(c2.close);

      // Wait for both to be announced server-side.
      for (var i = 0; i < 200 && peers.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(peers.length, 2, reason: 'server should accept both peers');
      expect(c1.driver.handshakeComplete, isTrue);
      expect(c2.driver.handshakeComplete, isTrue);

      // Cross-check independence: send distinct payloads on each client.
      const m1 = '<stream:stream id="A"/>';
      const m2 = '<stream:stream id="B"/>';
      c1.stream.writeBytes(utf8.encode(m1));
      c1.flush();
      c2.stream.writeBytes(utf8.encode(m2));
      c2.flush();

      final got1 = utf8.decode(
          await _readWhenReady(peers[0].stream)
              .timeout(const Duration(seconds: 5)));
      final got2 = utf8.decode(
          await _readWhenReady(peers[1].stream)
              .timeout(const Duration(seconds: 5)));
      expect({got1, got2}, {m1, m2});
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
