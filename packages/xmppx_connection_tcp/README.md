# xmppx_connection_tcp

TCP and TLS transport (`dart:io` `Socket` / `SecureSocket`) for the
xmppx `Connection`. Implements RFC 6120 §3.2 and STARTTLS upgrade.

```dart
final conn = ConnectionTCP();
await conn.connect('xmpp://example.com:5222');
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/net-tcp + @xmpp/tcp, ported to Dart by the xmppx authors.
