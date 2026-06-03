# xmppx_iq

IQ request/reply caller and callee for XMPP, with route registration
and per-request timeouts. Port of `@xmpp/iq`.

```dart
final caller = IqCaller(entity: client);
final result = await caller.request(
  xml('iq', {'type': 'get', 'to': 'example.com'},
      [xml('query', {'xmlns': 'http://jabber.org/protocol/disco#info'})]),
);
```

```dart
final callee = IqCallee(entity: server, middleware: mw);
callee.get('jabber:iq:roster', (ctx) async => xml('query'));
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/iq, ported to Dart by the xmppx authors.
