# xmppx_id

Random stanza-id generator used by xmppx for iq id allocation
(6-byte hex; RFC 6120 §8 recommendations).

```dart
import 'package:xmppx_id/xmppx_id.dart';

final id = nextId(); // e.g. 'a3f1c2b8'
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/id, ported to Dart by the xmppx authors.
