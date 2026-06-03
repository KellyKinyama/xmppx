# xmppx_uri

Parser for [XEP-0147 `xmpp:` URIs](https://xmpp.org/extensions/xep-0147.html).
Dart port of [`@xmpp/uri`](https://github.com/xmppjs/xmpp.js/tree/main/packages/uri).

## Forms

Two forms are accepted:

| Form | Example |
|------|---------|
| no authority | `xmpp:bob@example.com?message;body=hi` |
| with authority | `xmpp://alice@example.com/bob@example.com?message` |

The query (everything after `?`) is split on `;`. The **first** segment
is the action keyword (`message`, `join`, `subscribe`, ...). The rest
are `name=value` pairs or valueless flag names; both values and JIDs
are run through `Uri.decodeComponent` / `Uri.decodeQueryComponent`.

## Usage

```dart
import 'package:xmppx_uri/xmppx_uri.dart';

final uri = parseXmppUri('xmpp:bob@example.com?message;body=hello%20bob');

print(uri.path);                 // JID("bob@example.com")
print(uri.authority);            // null
print(uri.query!.type);          // "message"
print(uri.query!.params['body']); // "hello bob"
```

## Errors

* Input not starting with `xmpp:` → `FormatException`.
* `xmpp://` form missing the `/path` slash → `FormatException`.
