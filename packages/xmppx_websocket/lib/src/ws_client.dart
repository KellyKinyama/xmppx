import 'dart:io';

import 'ws_framing_transport.dart';

/// Open a WebSocket to [url] (ws:// or wss://), negotiate the `xmpp`
/// sub-protocol, and wrap it in a [WebSocketFramingTransport] suitable
/// for `Connection` / `Client`.
///
/// The returned transport is `isSecure: true` if [url] is `wss://`.
Future<WebSocketFramingTransport> connectWebSocketXmpp(
  String url, {
  Iterable<String>? protocols,
  Map<String, dynamic>? headers,
}) async {
  final ws = await WebSocket.connect(
    url,
    protocols: protocols ?? const ['xmpp'],
    headers: headers,
  );
  return WebSocketFramingTransport(
    ws,
    isSecure: url.toLowerCase().startsWith('wss://'),
  );
}
