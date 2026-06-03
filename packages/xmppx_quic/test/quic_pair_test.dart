// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39a in-process smoke: bring up two QUIC endpoints with ALPN
// xmpp-client, shuttle an XMPP <stream:stream> open + reply across a
// single bidi stream, verify byte-for-byte round-trip.

import 'dart:convert';

import 'package:dart_quiche/dart_quiche.dart';
import 'package:test/test.dart';
import 'package:xmppx_quic/xmppx_quic.dart';

void main() {
  group('xmppx_quic C39a in-process', () {
    test('bringUp completes the TLS handshake with ALPN xmpp-client', () {
      final pair = XmppQuicPair.bringUp();
      expect(pair.clientDriver.handshakeComplete, isTrue);
      expect(pair.serverDriver.handshakeComplete, isTrue);
      expect(pair.clientDriver.negotiatedAlpn, 'xmpp-client');
      expect(pair.serverDriver.negotiatedAlpn, 'xmpp-client');
    });

    test('bringUp honours a custom ALPN (xmpp-server)', () {
      final pair = XmppQuicPair.bringUp(alpn: XmppQuicPair.alpnXmppServer);
      expect(pair.clientDriver.negotiatedAlpn, 'xmpp-server');
      expect(pair.serverDriver.negotiatedAlpn, 'xmpp-server');
    });

    test('one bidi stream carries an XMPP stream-open + reply round-trip',
        () {
      final pair = XmppQuicPair.bringUp();

      const clientId = 0; // client-initiated bidi
      const serverId = 3; // server-initiated bidi (per QUIC stream-id rules)

      final cStream = XmppQuicStream(conn: pair.client, streamId: clientId);
      final sStream = XmppQuicStream(conn: pair.server, streamId: serverId);

      // 1) Client sends <stream:stream …>.
      const open =
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams' "
          "to='example.org' version='1.0'>";
      cStream.writeBytes(utf8.encode(open));

      // Ship app-epoch packet client → server.
      final c2s = pair.client.send(Epoch.application);
      expect(c2s, isNotNull, reason: 'client must have data to send');
      pair.server.recv(c2s!);

      // Server reads it whole.
      final serverIn =
          XmppQuicStream(conn: pair.server, streamId: clientId).readBytes();
      expect(utf8.decode(serverIn.$1), open);
      expect(serverIn.$2, isFalse);

      // 2) Server replies on its own bidi stream id.
      const reply =
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams' "
          "from='example.org' id='c2s-001' version='1.0'>";
      sStream.writeBytes(utf8.encode(reply));

      final s2c = pair.server.send(Epoch.application);
      expect(s2c, isNotNull);
      pair.client.recv(s2c!);

      final clientIn =
          XmppQuicStream(conn: pair.client, streamId: serverId).readBytes();
      expect(utf8.decode(clientIn.$1), reply);
      expect(clientIn.$2, isFalse);
    });
  });
}
