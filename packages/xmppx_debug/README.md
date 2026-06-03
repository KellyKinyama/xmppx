# xmppx_debug

Wire-tracing helpers for [xmppx](https://github.com/xmppx/xmppx) — port of
the JavaScript [`@xmpp/debug`](https://github.com/xmppjs/xmpp.js/tree/main/packages/debug)
package.

Attaches an inbound / outbound listener to any xmppx entity (client,
component, server stream) and prints each stanza as it crosses the wire,
with SASL, SASL2 and FAST token payloads redacted so credentials never
land in your logs.

## Install

```yaml
dependencies:
  xmppx_debug: ^0.0.1
```

## Usage

```dart
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_debug/xmppx_debug.dart';

void main() async {
  final client = createClient(/* ... */);

  // true = also print local stanzas being sent. false = inbound only.
  installDebug(client, force: true);

  await client.start();
}
```

Output:

```
IN
  <stream:features xmlns:stream="http://etherx.jabber.org/streams">
    <mechanisms xmlns="urn:ietf:params:xml:ns:xmpp-sasl">
      <mechanism>PLAIN</mechanism>
    </mechanisms>
  </stream:features>

OUT
  <auth xmlns="urn:ietf:params:xml:ns:xmpp-sasl" mechanism="PLAIN">
    [redacted]
  </auth>
```

## Redaction

The following elements have their text and child content replaced with
`[redacted]` before printing:

- `<auth/>` and `<response/>` (SASL — RFC 6120 §6.4)
- `<authenticate/>` and `<response/>` (SASL2 — XEP-0388)
- `<token/>` and `<fast/>` (FAST — XEP-0484)
- `<initiator/>` and `<request-token/>` payloads inside SASL2

If you need to inspect a particular redacted element during local
development, drop the `installDebug` call and use `hideSensitive` /
`cloneElement` directly to scrub only the parts you don't want logged.

## License

ISC — see [LICENSE](LICENSE).
