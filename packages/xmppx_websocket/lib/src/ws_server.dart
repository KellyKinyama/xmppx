import 'dart:async';
import 'dart:io';

import 'package:xmppx_server/xmppx_server.dart';

import 'ws_framing_transport.dart';

/// Upgrade a single [HttpRequest] to a WebSocket and attach it to [server]
/// as a new XMPP client session via the RFC 7395 framing bridge.
///
/// Returns the created [ServerStream], or `null` if the request did not
/// carry a valid WebSocket upgrade (in which case a 400 response is
/// written and the response is closed).
Future<ServerStream?> acceptWebSocketXmpp(
  Server server,
  HttpRequest request, {
  bool isSecure = false,
}) async {
  if (!WebSocketTransformer.isUpgradeRequest(request)) {
    request.response.statusCode = HttpStatus.badRequest;
    await request.response.close();
    return null;
  }
  final ws = await WebSocketTransformer.upgrade(
    request,
    protocolSelector: (List<String> protocols) =>
        protocols.contains('xmpp') ? 'xmpp' : protocols.first,
  );
  final transport = WebSocketFramingTransport(ws, isSecure: isSecure);
  return server.acceptTransport(transport);
}

/// Bind an [HttpServer] on `host:port` (or use a supplied [existing] one)
/// and forward every request whose path matches [path] to [Server] as a
/// WebSocket-framed XMPP session. Other requests get a 404.
///
/// Returns the [HttpServer] so callers can close it. If [securityContext]
/// is supplied, the listener is HTTPS (wss://).
Future<HttpServer> serveWebSocketXmpp(
  Server server, {
  String host = '0.0.0.0',
  int port = 5280,
  String path = '/xmpp-websocket',
  SecurityContext? securityContext,
  HttpServer? existing,
}) async {
  final http = existing ??
      (securityContext == null
          ? await HttpServer.bind(host, port)
          : await HttpServer.bindSecure(host, port, securityContext));
  http.listen((HttpRequest req) async {
    if (req.uri.path != path) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    await acceptWebSocketXmpp(
      server,
      req,
      isSecure: securityContext != null,
    );
  });
  return http;
}
