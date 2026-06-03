// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// `xmppx_client.Client.quic(...)`-style factory built on top of
// `XmppQuicClientSocket` + `QuicTransport`. Lives in xmppx_quic (not
// xmppx_client) so that xmppx_client keeps its SDK ^3.6 floor and stays
// publishable to pub.dev independent of dart-quiche.

import 'dart:async';

import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_jid/xmppx_jid.dart';

import 'quic_transport.dart';
import 'quic_udp_socket.dart';

/// XMPP-over-QUIC (XEP-0467) factories for `xmppx_client.Client`.
abstract final class XmppQuicClient {
  /// Dial `host:port` over UDP/QUIC with ALPN `xmpp-client`, wrap the
  /// connection in a `Client`, but do NOT run SASL/binding yet.
  static Future<Client> connect({
    required String host,
    int port = 443,
    String? sniHostname,
    String? resource,
  }) async {
    final sock = await XmppQuicClientSocket.connect(
      host,
      port,
      alpn: 'xmpp-client',
      sniHostname: sniHostname ?? host,
    );
    final transport = QuicTransport.fromClient(sock);
    final conn = Connection(transport: transport);
    return Client(connection: conn, resource: resource);
  }

  /// Dial over QUIC and run [Client.start] with [jid] / [password].
  /// Returns the online client.
  static Future<Client> start({
    required String host,
    int port = 443,
    required JID jid,
    required String password,
    String? sniHostname,
    String? resource,
  }) async {
    final c = await connect(
      host: host,
      port: port,
      sniHostname: sniHostname,
      resource: resource,
    );
    try {
      await c.start(jid: jid, password: password);
      return c;
    } catch (_) {
      await c.stop(timeout: const Duration(milliseconds: 500));
      rethrow;
    }
  }
}
