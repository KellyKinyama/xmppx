# xmppx_jid

XMPP JID (Jabber ID) primitives. Dart port of
[`@xmpp/jid`](https://github.com/xmppjs/xmpp.js/tree/main/packages/jid).
Implements parsing and stringification per RFC 6122 / 7622 and the
local-part escaping rules of
[XEP-0106](https://xmpp.org/extensions/xep-0106.html).

## Usage

```dart
import 'package:xmppx_jid/xmppx_jid.dart';

final jid = parseJid('alice@example.com/Phone');
print(jid.local);    // 'alice'
print(jid.domain);   // 'example.com'
print(jid.resource); // 'Phone'
print(jid.bare());   // JID('alice', 'example.com')

// Build one explicitly.
final domain = JID(null, 'example.com');
final user = JID('bob', 'example.com');
final full = JID('bob', 'example.com', 'Laptop');

// XEP-0106 escape / unescape for unusual local-part characters.
import 'package:xmppx_jid/xmppx_jid.dart' show escape, unescape;
print(escape("o'brien")); // "o\\27brien"
```

`parseJid` throws `FormatException` on malformed input. Equality and
hashing compare on (`local`, `domain`, `resource`).

## License

ISC — see [LICENSE](LICENSE).
