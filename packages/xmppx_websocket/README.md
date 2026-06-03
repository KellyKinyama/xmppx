# xmppx_websocket

RFC 7395 WebSocket framing transport adapter for xmppx — works
client-side over `ws://` and `wss://`, and server-side via
`xmppx_server`.

```dart
final client = createClient(
  service: 'wss://example.com/xmpp-websocket',
  domain: 'example.com',
  username: 'alice',
  password: '****',
);
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/websocket, ported to Dart by the xmppx authors.
