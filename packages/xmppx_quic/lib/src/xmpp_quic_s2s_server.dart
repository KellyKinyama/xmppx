// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Inbound s2s adapter for xmppx_s2s: every accepted QUIC peer is wired
// into [S2SManager] as an [S2sChannel] so the existing dialback /
// SASL-EXTERNAL / stanza-routing pipeline runs unchanged over a single
// QUIC bidi stream (XEP-0467 §3, ALPN `xmpp-server`).
//
// Outbound s2s dial over QUIC is a follow-up (still TCP today).

import 'dart:async';
import 'dart:io';

import 'package:xmppx_s2s/xmppx_s2s.dart';

import 'quic_transport.dart';
import 'quic_udp_socket.dart';

class _QuicS2sChannel implements S2sChannel {
  _QuicS2sChannel(this._peer) : _transport = QuicTransport.fromServerPeer(_peer);

  final XmppQuicServerConnection _peer;
  final QuicTransport _transport;

  @override
  void add(List<int> data) {
    _transport.add(data);
  }

  @override
  Future<void> flush() async {
    _peer.flush();
  }

  @override
  Future<void> close() => _transport.close();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> data) onData, {
    void Function()? onDone,
    void Function(Object error)? onError,
  }) =>
      _transport.incoming.listen(
        onData,
        onDone: onDone,
        onError: onError,
      );

  @override
  bool get isEncrypted => true;

  @override
  X509Certificate? get peerCertificate => null;

  @override
  bool get canStartTls => false;

  @override
  Future<S2sChannel> startTls(SecurityContext context) =>
      throw UnsupportedError('QUIC is already TLS 1.3; STARTTLS not applicable');
}

/// Binds an [XmppQuicServerSocket] on UDP [port] and feeds every
/// accepted QUIC peer into [manager] via [S2SManager.acceptChannel].
class XmppQuicS2sServer {
  XmppQuicS2sServer._(this._socket, this._sub);

  final XmppQuicServerSocket _socket;
  final StreamSubscription<XmppQuicServerConnection> _sub;

  int get port => _socket.port;

  static Future<XmppQuicS2sServer> bind(
    S2SManager manager, {
    InternetAddress? address,
    int port = 443,
    String alpn = 'xmpp-server',
  }) async {
    final sock = await XmppQuicServerSocket.bind(
      address ?? InternetAddress.loopbackIPv4,
      port,
      alpn: alpn,
    );
    final sub = sock.incoming.listen((peer) {
      manager.acceptChannel(
        _QuicS2sChannel(peer),
        clientIp: peer.remoteAddress.address,
      );
    });
    return XmppQuicS2sServer._(sock, sub);
  }

  Future<void> close() async {
    await _sub.cancel();
    await _socket.close();
  }
}
