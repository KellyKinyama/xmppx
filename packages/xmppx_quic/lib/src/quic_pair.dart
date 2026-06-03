// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// In-process QUIC pair for XEP-0467 XMPP-over-QUIC (C39a scaffold).
// Drives the full TLS 1.3 handshake between two in-memory `Connection`s
// using the high-level `TlsClientDriver` / `TlsServerDriver` from
// dart-quiche, then hands back a pair ready for application-epoch
// stream IO under the negotiated ALPN.

import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart';
// Extension `installInitialKeys` on PktNumSpaceMap lives here and is
// not yet re-exported from package:dart_quiche/dart_quiche.dart
// (xmppx-feedback item #8, round 2 candidate).
// ignore: implementation_imports
import 'package:dart_quiche/src/handshake_keys.dart';

/// Result of bringing up an in-process XMPP-over-QUIC pair.
class XmppQuicPair {
  XmppQuicPair._({
    required this.client,
    required this.server,
    required this.clientDriver,
    required this.serverDriver,
  });

  /// Client-side QUIC connection. Ready for `streamSend` / `streamRecv`
  /// at [Epoch.application].
  final Connection client;

  /// Server-side QUIC connection.
  final Connection server;

  /// Client TLS driver. After [bringUp] returns, `handshakeComplete` is
  /// true and [TlsClientDriver.negotiatedAlpn] equals the ALPN passed to
  /// [bringUp].
  final TlsClientDriver clientDriver;

  /// Server TLS driver.
  final TlsServerDriver serverDriver;

  /// Default client ALPN per XEP-0467 §3.1.
  static const String alpnXmppClient = 'xmpp-client';

  /// Default server ALPN per XEP-0467 §3.1.
  static const String alpnXmppServer = 'xmpp-server';

  /// Run a complete in-memory TLS handshake and return both endpoints.
  ///
  /// Packets are shuttled between the two `Connection`s directly via
  /// `send` / `recv` — no UDP socket is involved. This is the C39a
  /// smoke harness; real socket transport arrives in C39b.
  ///
  /// [alpn] is offered by the client and accepted by the server. Both
  /// drivers must agree (`negotiatedAlpn == alpn`) or [bringUp] throws.
  static XmppQuicPair bringUp({
    String hostname = 'localhost',
    String alpn = alpnXmppClient,
  }) {
    final dcid = Uint8List.fromList(const [
      0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08, //
    ]);
    final clientScid = Uint8List.fromList(const [
      0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, //
    ]);
    final serverScid = Uint8List.fromList(const [
      0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, //
    ]);

    final cert = generateSelfSignedP256Cert();

    final clientConn =
        Connection(localCid: clientScid, isServer: false, peerCid: dcid)
          ..spaces.installInitialKeys(
            cid: dcid,
            version: protocolVersionV1,
            isServer: false,
          );
    final serverConn = Connection(localCid: serverScid, isServer: true)
      ..spaces.installInitialKeys(
        cid: dcid,
        version: protocolVersionV1,
        isServer: true,
      );

    final clientDriver = TlsClientDriver(
      conn: clientConn,
      hostname: hostname,
      alpns: [alpn],
    );
    final serverDriver = TlsServerDriver(
      conn: serverConn,
      serverCert: cert,
      originalDcid: dcid,
      alpn: alpn,
    );

    clientDriver.start();

    // CH → server
    final ch = clientConn.send(Epoch.initial);
    if (ch == null) {
      throw StateError('xmppx_quic: client failed to stage ClientHello');
    }
    final rxCh = serverConn.recv(ch);
    serverConn.peerCid = rxCh.sourceCid!.bytes;
    serverDriver.poll();

    // SH+ACK and EE||Cert||CV → client
    final sInit = serverConn.send(Epoch.initial);
    final sHs = serverConn.send(Epoch.handshake);
    if (sInit == null || sHs == null) {
      throw StateError('xmppx_quic: server failed to stage SH/Handshake');
    }
    clientConn.recv(sInit);
    clientDriver.poll();
    clientConn.recv(sHs);
    clientDriver.poll();

    // Client Finished → server
    final cHs = clientConn.send(Epoch.handshake);
    if (cHs == null) {
      throw StateError('xmppx_quic: client failed to stage Finished');
    }
    serverConn.recv(cHs);
    serverDriver.poll();

    if (!clientDriver.handshakeComplete || !serverDriver.handshakeComplete) {
      throw StateError(
        'xmppx_quic: handshake did not complete '
        '(client=${clientDriver.handshakeComplete}, '
        'server=${serverDriver.handshakeComplete})',
      );
    }
    if (clientDriver.negotiatedAlpn != alpn) {
      throw StateError(
        'xmppx_quic: ALPN mismatch — wanted "$alpn", '
        'server negotiated "${clientDriver.negotiatedAlpn}"',
      );
    }

    return XmppQuicPair._(
      client: clientConn,
      server: serverConn,
      clientDriver: clientDriver,
      serverDriver: serverDriver,
    );
  }
}
