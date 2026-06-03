# xmppx_xml

Streaming XML primitives for XMPP. The Dart counterpart of
[`ltx`](https://github.com/xmppjs/ltx) as used by xmpp.js.

## API

```dart
import 'package:xmppx_xml/xmppx_xml.dart';

// Build a stanza.
final iq = Element('iq', {'type': 'get', 'id': '1'})
  ..c('query', {'xmlns': 'jabber:iq:roster'});

print(iq);
// <iq type="get" id="1"><query xmlns="jabber:iq:roster"/></iq>

// Parse a chunked stream.
final parser = Parser();
parser.onStart = (root) => print('opened ${root.name}');
parser.onElement = (el) => print('top-level: ${el.name}');
parser.onEnd = () => print('stream ended');
parser.write("<stream:stream xmlns='jabber:client' "
             "xmlns:stream='http://etherx.jabber.org/streams'>");
parser.write('<presence/>');
parser.write('</stream:stream>');
```

## `Element` highlights

| Member | Purpose |
|--------|---------|
| `c(name, [attrs])` | append + return a child element |
| `t(text)` | append text, return `this` for chaining |
| `getChild(name, [ns])` / `getChildren(name, [ns])` | lookup by local name + namespace |
| `getChildText(name, [ns])` | shortcut for `getChild(...)?.text` |
| `getNS()` | resolve element namespace (walks `xmlns:prefix` up the tree) |
| `isA(name, [ns])` | matches `<foo xmlns='…'/>` regardless of prefix |
| `toString()` | canonical serialization with escaped attrs and text |
| `openTag()` / `closeTag()` | useful for incremental stream writers |

`children` is a `List<Object>` of mixed `Element` and `String`
fragments — same shape as `ltx`.

## License

ISC — see [LICENSE](LICENSE).
