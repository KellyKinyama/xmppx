# xmppx_error

`XMPPError` value type for RFC 6120 §4.9.2 stream errors and §8.3
stanza errors with structured `condition`, `type` and `text` fields.

```dart
import 'package:xmppx_error/xmppx_error.dart';

throw XMPPError('not-authorized', 'invalid credentials');
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/error, ported to Dart by the xmppx authors.
