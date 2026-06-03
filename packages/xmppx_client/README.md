# xmppx_client

High-level XMPP client facade that wires together transports
(`xmppx_connection_tcp`), SASL (PLAIN + SCRAM-SHA-1 / -256),
resource binding, session establishment and middleware.

```dart
import 'package:xmppx_client/xmppx_client.dart';

final client = createClient(
  service: 'xmpp://example.com',
  domain: 'example.com',
  username: 'alice',
  password: '****',
);

client.on('online', (jid) => print('logged in as $jid'));
client.on('stanza', (s) => print('<<< $s'));

await client.start();
```

See the workspace [README](https://github.com/xmppx/xmppx#readme) for full docs.

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/client, ported to Dart by the xmppx authors.
