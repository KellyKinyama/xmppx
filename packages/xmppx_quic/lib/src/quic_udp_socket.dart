// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// XMPP-over-QUIC (XEP-0467) UDP socket transport.
// C39b: real UDP transport on loopback.
// C39c: server demuxes multiple peers by destination connection ID.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' hide Stream;
// ignore: implementation_imports
import 'package:dart_quiche/src/handshake_keys.dart';

import 'xmpp_quic_stream.dart';

final Random _rng = Random.secure();

Uint8List _randomCid([int len = 8]) {
  final b = Uint8List(len);
  for (var i = 0; i < len; i++) {
    b[i] = _rng.nextInt(256);
  }
  return b;
}

String _hex(Uint8List b) {
  final sb = StringBuffer();
  for (final x in b) {
    sb.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

void _drain(Connection conn, RawDatagramSocket sock, InternetAddress addr,
    int port) {
  // Per-epoch drain. We do NOT use `Connection.sendNext()` because it
  // coalesces multiple epochs into one datagram per RFC 9000 §12.2, but
  // `Connection.recv` currently processes only the first packet of an
  // inbound buffer — coalescing on this side would silently drop the
  // Handshake packet on the peer.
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

  XmppQuicStream get stream => XmppQuicStream(conn: conn, streamId: 0);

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

    final dcid = _randomCid();
    final scid = _randomCid();
    final conn = Connection(
      localCid: scid,
      isServer: false,
      peerCid: dcid,
    )..spaces.installInitialKeys(
        cid: dcid,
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

  void flush() => _drain(conn, socket, remoteAddress, remotePort);

  Future<void> close() async {
    conn.closeApplication(appErrorCode: 0, reason: 'bye');
    flush();
    socket.close();
  }
}

class _PeerState {
  _PeerState({
    required this.conn,
    required this.driver,
    required this.serverScid,
    required this.addr,
    required this.port,
  });
  final Connection conn;
  final TlsServerDriver driver;
  final Uint8List serverScid;
  InternetAddress addr;
  int port;
  bool announced = false;
}

/// XMPP-over-QUIC server. Demuxes multiple concurrent peers by the
/// initial destination CID the client picked (RFC 9000 §17.2.5.1).
class XmppQuicServerSocket {
  XmppQuicServerSocket._({
    required this.socket,
    required this.alpn,
    required this.serverCert,
  });

  final RawDatagramSocket socket;
  final String alpn;
  final dynamic serverCert;

  Stream<XmppQuicServerConnection> get incoming => _incoming.stream;
  final StreamController<XmppQuicServerConnection> _incoming =
      StreamController.broadcast();

  /// Resolves to the first accepted peer (handshake complete).
  Future<XmppQuicServerConnection> get firstPeer =>
      incoming.first.timeout(const Duration(seconds: 5));

  // DCID-keyed peer table. We store entries under BOTH the client's
  // initial DCID (used in Initial packets) AND the server's chosen SCID
  // (used in all subsequent packets once the client switches DCID).
  final Map<String, _PeerState> _peers = {};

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
      final dcid = _peekDcid(dg.data);
      if (dcid == null) return;
      final key = _hex(dcid);

      var peer = _peers[key];
      if (peer == null) {
        // New peer — only valid on Initial (long header). Drop stray
        // shorts that don't match a known CID.
        if ((dg.data[0] & 0x80) == 0) return;
        final serverScid = _randomCid();
        final conn = Connection(localCid: serverScid, isServer: true)
          ..spaces.installInitialKeys(
            cid: dcid,
            version: protocolVersionV1,
            isServer: true,
          );
        final driver = TlsServerDriver(
          conn: conn,
          serverCert: serverCert,
          originalDcid: dcid,
          alpn: alpn,
        );
        peer = _PeerState(
          conn: conn,
          driver: driver,
          serverScid: serverScid,
          addr: dg.address,
          port: dg.port,
        );
        _peers[key] = peer;
        _peers[_hex(serverScid)] = peer;

        final rx = conn.recv(dg.data);
        if (rx.sourceCid != null) {
          conn.peerCid = rx.sourceCid!.bytes;
        }
      } else {
        peer.addr = dg.address;
        peer.port = dg.port;
        peer.conn.recv(dg.data);
      }

      while (peer.driver.poll()) {}
      _drain(peer.conn, socket, peer.addr, peer.port);
      if (peer.driver.handshakeComplete && !peer.announced) {
        peer.announced = true;
        _incoming.add(XmppQuicServerConnection._(this, peer));
      }
    } catch (e, st) {
      if (!_incoming.isClosed) _incoming.addError(e, st);
    }
  }

  /// Decode the destination CID from a QUIC packet header.
  /// Long-header (bit 7 = 1): byte0 | version(4) | dcid_len(1) | dcid | ...
  /// Short-header (bit 7 = 0): byte0 | dcid (length implicit — we issue
  /// 8-byte SCIDs).
  Uint8List? _peekDcid(Uint8List data) {
    if (data.isEmpty) return null;
    final first = data[0];
    if ((first & 0x80) != 0) {
      if (data.length < 6) return null;
      final dcidLen = data[5];
      if (data.length < 6 + dcidLen) return null;
      return Uint8List.sublistView(data, 6, 6 + dcidLen);
    }
    const len = 8;
    if (data.length < 1 + len) return null;
    return Uint8List.sublistView(data, 1, 1 + len);
  }

  Future<void> close() async {
    final unique = <_PeerState>{..._peers.values};
    for (final peer in unique) {
      peer.conn.closeApplication(appErrorCode: 0, reason: 'bye');
      _drain(peer.conn, socket, peer.addr, peer.port);
    }
    await _incoming.close();
    socket.close();
  }
}

/// Server-side view of a single accepted peer.
class XmppQuicServerConnection {
  XmppQuicServerConnection._(this._owner, this._peer);
  final XmppQuicServerSocket _owner;
  final _PeerState _peer;

  Connection get conn => _peer.conn;
  TlsServerDriver get driver => _peer.driver;

  XmppQuicStream get stream => XmppQuicStream(conn: conn, streamId: 0);

  InternetAddress get remoteAddress => _peer.addr;
  int get remotePort => _peer.port;

  void flush() => _drain(conn, _owner.socket, _peer.addr, _peer.port);
}
