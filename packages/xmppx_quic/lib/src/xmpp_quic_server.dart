import 'dart:async';
import 'dart:io';

import 'package:xmppx_server/xmppx_server.dart';

import 'quic_transport.dart';
import 'quic_udp_socket.dart';

/// Binds an [XmppQuicServerSocket] on UDP [port] and feeds every
/// accepted QUIC peer into [server] via [Server.acceptTransport],
/// wiring the existing c2s/SASL/bind/routing pipeline over a single
/// QUIC bidi stream per peer (XEP-0467 §3).
///
/// Returns a handle that owns the UDP socket plus the incoming-peer
/// subscription; call [close] to stop accepting and tear everything
/// down.
class XmppQuicServer {
  XmppQuicServer._(this._socket, this._sub);

  final XmppQuicServerSocket _socket;
  final StreamSubscription<XmppQuicServerConnection> _sub;

  /// Bound UDP port (useful when [bind] was called with `port: 0`).
  int get port => _socket.port;

  static Future<XmppQuicServer> bind(
    Server server, {
    InternetAddress? address,
    int port = 443,
    String alpn = 'xmpp-client',
  }) async {
    final sock = await XmppQuicServerSocket.bind(
      address ?? InternetAddress.loopbackIPv4,
      port,
      alpn: alpn,
    );
    final sub = sock.incoming.listen((peer) {
      server.acceptTransport(
        QuicTransport.fromServerPeer(peer),
        clientIp: peer.remoteAddress.address,
      );
    });
    return XmppQuicServer._(sock, sub);
  }

  Future<void> close() async {
    await _sub.cancel();
    await _socket.close();
  }
}
