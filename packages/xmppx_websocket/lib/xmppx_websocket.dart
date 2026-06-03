/// WebSocket framing (RFC 7395) transport for xmppx.
library xmppx_websocket;

export 'src/ws_framing_transport.dart' show WebSocketFramingTransport;
export 'src/ws_server.dart' show acceptWebSocketXmpp, serveWebSocketXmpp;
export 'src/ws_client.dart' show connectWebSocketXmpp;
