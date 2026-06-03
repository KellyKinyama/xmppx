// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39b: real UDP socket transport for XMPP-over-QUIC (XEP-0467).
// Runs a 1:1 client/server pair over `RawDatagramSocket` on loopback
// (single peer per socket — multi-peer demux is C39c).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart';
// ignore: implementation_imports
import 'package:dart_quiche/src/handshake_keys.dart';

import 'xmpp_quic_stream.dart';

/// Initial DCID picked by the client (RFC 9000 §17.2.5.1: opaque).
final Uint8List _kClientDcid = Uint8List.fromList(const [
  0x83, 0x94, 0xc8, 0xf0, 0x3e, 0x51, 0x57, 0x08, //
]);

final Uint8List _kClientScid = Uint8List.fromList(const [
  0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, //
]);

final Uint8List _kServerScid = Uint8List.fromList(const [
  0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x00, 0x11, //
]);

void _drain(Connection conn, RawDatagramSocket sock, InternetAddress addr,
    int port) {
  // Send each epoch as its own UDP datagram. We do NOT use
  // `Connection.sendNext()` because it coalesces multiple epochs into
  // one datagram per RFC 9000 §12.2, but `Connection.recv` currently
  // processes only the first packet of an inbound buffer — coalescing
  // on this side would silently drop the Handshake packet on the peer.
  const epochs = [Epoch.initial, Epoch.handshake, Epoch.application];
  var sent = true;
  while (sent) {
    sent = false;
    for (final e in epochs) {
      final pkt = conn.send(e);
      if (pkt != null) {
        sock.send(pkt, addr, port);
        sent = true;
      }
    }
  }
}

/// XMPP-over-QUIC client wrapping a single `RawDatagramSocket`.
class XmppQuicClientSocket {
  XmppQuicClientSocket._({
    required this.socket,
    required this.conn,
    required this.driver,
    required this.remoteAddress,
    required this.remotePort,
  });

  final RawDatagramSocket socket;
  final Connection conn;
  final TlsClientDriver driver;
  final InternetAddress remoteAddress;
  final int remotePort;

  /// Bidi stream id 0 carries the XMPP `<stream:stream>` per XEP-0467 §3.2.
  XmppQuicStream get stream => XmppQuicStream(conn: conn, streamId: 0);

  /// Open a QUIC connection to [host]:[port], negotiate [alpn], and
  /// return once the TLS 1.3 handshake has completed.
  static Future<XmppQuicClientSocket> connect(
    String host,
    int port, {
    String alpn = 'xmpp-client',
    String? sniHostname,
  }) async {
    final addrs = await InternetAddress.lookup(host);
    if (addrs.isEmpty) {
      throw StateError('xmppx_quic: no address for $host');
    }
    final remote = addrs.first;

    final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);

    final conn = Connection(
      localCid: _kClientScid,
      isServer: false,
      peerCid: _kClientDcid,
    )..spaces.installInitialKeys(
        cid: _kClientDcid,
        version: protocolVersionV1,
        isServer: false,
      );
    final driver = TlsClientDriver(
      conn: conn,
      hostname: sniHostname ?? host,
      alpns: [alpn],
    );

    final done = Completer<void>();
    sock.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = sock.receive();
      if (dg == null) return;
      try {
        conn.recv(dg.data);
        while (driver.poll()) {}
        _drain(conn, sock, remote, port);
        if (driver.handshakeComplete && !done.isCompleted) {
          done.complete();
        }
      } catch (e, st) {
        if (!done.isCompleted) done.completeError(e, st);
      }
    });

    // Kick off the handshake.
    driver.start();
    _drain(conn, sock, remote, port);

    await done.future.timeout(const Duration(seconds: 5));
    return XmppQuicClientSocket._(
      socket: sock,
      conn: conn,
      driver: driver,
      remoteAddress: remote,
      remotePort: port,
    );
  }

  /// Push any app data queued via [stream]`.writeBytes` onto the wire.
  void flush() => _drain(conn, socket, remoteAddress, remotePort);

  Future<void> close() async {
    conn.closeApplication(appErrorCode: 0, reason: 'bye');
    flush();
    socket.close();
  }
}

/// Single-peer XMPP-over-QUIC server. C39b accepts exactly one client
/// per socket; C39c will demux by destination CID.
class XmppQuicServerSocket {
  XmppQuicServerSocket._({
    required this.socket,
    required this.alpn,
    required this.serverCert,
  });

  final RawDatagramSocket socket;
  final String alpn;
  final dynamic serverCert;

  /// Resolves once the first peer completes the handshake.
  Future<XmppQuicServerConnection> get firstPeer => _firstPeer.future;
  final Completer<XmppQuicServerConnection> _firstPeer = Completer();

  Connection? _conn;
  TlsServerDriver? _driver;
  InternetAddress? _peerAddr;
  int? _peerPort;

  static Future<XmppQuicServerSocket> bind(
    InternetAddress address,
    int port, {
    String alpn = 'xmpp-client',
  }) async {
    final sock = await RawDatagramSocket.bind(address, port);
    final cert = generateSelfSignedP256Cert();
    final srv = XmppQuicServerSocket._(
      socket: sock,
      alpn: alpn,
      serverCert: cert,
    );
    sock.listen(srv._onEvent);
    return srv;
  }

  int get port => socket.port;

  void _onEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = socket.receive();
    if (dg == null) return;
    try {
      if (_conn == null) {
        // First datagram: spin up the server-side connection.
        final conn = Connection(localCid: _kServerScid, isServer: true)
          ..spaces.installInitialKeys(
            cid: _kClientDcid,
            version: protocolVersionV1,
            isServer: true,
          );
        final driver = TlsServerDriver(
          conn: conn,
          serverCert: serverCert,
          originalDcid: _kClientDcid,
          alpn: alpn,
        );
        final rx = conn.recv(dg.data);
        if (rx.sourceCid != null) {
          conn.peerCid = rx.sourceCid!.bytes;
        }
        while (driver.poll()) {}
        _conn = conn;
        _driver = driver;
        _peerAddr = dg.address;
        _peerPort = dg.port;
        _drain(conn, socket, _peerAddr!, _peerPort!);
        if (driver.handshakeComplete && !_firstPeer.isCompleted) {
          _firstPeer.complete(
            XmppQuicServerConnection._(this, conn, driver),
          );
        }
        return;
      }

      _conn!.recv(dg.data);
      while (_driver!.poll()) {}
      _drain(_conn!, socket, _peerAddr!, _peerPort!);
      if (_driver!.handshakeComplete && !_firstPeer.isCompleted) {
        _firstPeer.complete(
          XmppQuicServerConnection._(this, _conn!, _driver!),
        );
      }
    } catch (e, st) {
      if (!_firstPeer.isCompleted) _firstPeer.completeError(e, st);
    }
  }

  Future<void> close() async {
    _conn?.closeApplication(appErrorCode: 0, reason: 'bye');
    if (_conn != null && _peerAddr != null && _peerPort != null) {
      _drain(_conn!, socket, _peerAddr!, _peerPort!);
    }
    socket.close();
  }
}

/// Server-side view of a single accepted peer.
class XmppQuicServerConnection {
  XmppQuicServerConnection._(this._owner, this.conn, this.driver);
  final XmppQuicServerSocket _owner;
  final Connection conn;
  final TlsServerDriver driver;

  /// Server-side bidi stream id 0 (mirror of the client's stream 0).
  XmppQuicStream get stream => XmppQuicStream(conn: conn, streamId: 0);

  void flush() => _drain(
        conn,
        _owner.socket,
        _owner._peerAddr!,
        _owner._peerPort!,
      );
}
