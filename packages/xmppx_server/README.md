# xmppx_server

Embeddable XMPP server with c2s, SASL (PLAIN, SCRAM-SHA-1, SCRAM-SHA-256,
SASL2, FAST), resource binding, routing, and 35+ XEPs (TLS, MUC, PEP,
MAM, Carbons, Stream Management, Service Discovery, vCard, PubSub …).

```dart
import 'package:xmppx_server/xmppx_server.dart';

final srv = Server(
  domain: 'example.com',
  storage: SqliteStorage('xmppx.db'),
  tls: TlsConfig(certPath: 'fullchain.pem', keyPath: 'privkey.pem'),
);
await srv.listen(c2sPort: 5222, s2sPort: 5269);
```

See the workspace [README](https://github.com/xmppx/xmppx#readme) for the full feature list.

## License

ISC — see [LICENSE](LICENSE). New in xmppx (no upstream @xmpp/server equivalent).
