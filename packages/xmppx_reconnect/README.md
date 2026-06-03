# xmppx_reconnect

Exponential-backoff auto-reconnect supervisor for an xmppx `Client`
connection. Port of `@xmpp/reconnect`.

```dart
final rc = Reconnect(client, delay: const Duration(seconds: 1));
rc.start();
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/reconnect, ported to Dart by the xmppx authors.
