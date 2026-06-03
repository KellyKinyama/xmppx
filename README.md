# xmppx

[![tests](https://img.shields.io/badge/tests-350+%20passing-success)](#running-tests)
[![dart](https://img.shields.io/badge/dart-%5E3.5-blue)](https://dart.dev)

**xmppx** is a Dart-native [XMPP](https://xmpp.org) stack. It started as a
port of the JavaScript [xmpp.js](https://github.com/xmppjs/xmpp.js)
client library and has grown into a Pub workspace that ships both a
modular client *and* a self-hosting server suitable for tests and small
deployments.

> The JS reference implementation lives at `c:\www\js\xmpp.js`. All
> client packages keep parity with their `@xmpp/*` counterparts, plus
> several Dart-only additions (`xmppx_server`, `xmppx_s2s`,
> `xmppx_reconnect`, `xmppx_uri`, `xmppx_time`, ...).

---

## Layout

This repository is a single [`dart pub workspace`](https://dart.dev/tools/pub/workspaces).
Every component lives in its own package under `packages/xmppx_*` and can
be depended on independently.

```
xmppx/
├─ pubspec.yaml          # workspace root
└─ packages/
   ├─ xmppx_xml/         # streaming XML / Element / serializer
   ├─ xmppx_jid/         # JID parsing & normalization (RFC 7622)
   ├─ xmppx_events/      # Emitter (on/off/emit/once)
   ├─ xmppx_id/          # iq id generator
   ├─ xmppx_error/       # stream + stanza error helpers
   ├─ xmppx_middleware/  # incoming/outgoing pipeline
   ├─ xmppx_iq/          # IqCaller + IqCallee
   ├─ xmppx_connection/  # transport-agnostic stream lifecycle
   ├─ xmppx_connection_tcp/   # RFC 6120 TCP + STARTTLS transport
   ├─ xmppx_websocket/   # RFC 7395 ws/wss transport
   ├─ xmppx_bosh/        # XEP-0124 / XEP-0206 BOSH transport
   ├─ xmppx_stream_features/  # RFC 6120 §4.3 feature negotiation
   ├─ xmppx_sasl/        # SASL framework + SaslFactory
   ├─ xmppx_sasl_plain/  # SASL PLAIN
   ├─ xmppx_sasl_scram_sha1/    # SCRAM-SHA-1(-PLUS)
   ├─ xmppx_sasl_scram_sha256/  # SCRAM-SHA-256(-PLUS)
   ├─ xmppx_sasl_anonymous/     # SASL ANONYMOUS
   ├─ xmppx_resource_binding/   # RFC 6120 §7
   ├─ xmppx_session_establishment/  # RFC 3921 legacy session
   ├─ xmppx_client/      # high-level Client facade
   ├─ xmppx_component_core/     # XEP-0114 external component glue
   ├─ xmppx_server/      # standalone XMPP server (c2s + s2s host)
   ├─ xmppx_s2s/         # RFC 6120 §5 server-to-server dialer + SRV
   ├─ xmppx_reconnect/   # exponential-backoff reconnector
   ├─ xmppx_uri/         # XEP-0147 xmpp: URI parser
   └─ xmppx_time/        # XEP-0082 / XEP-0202 date helpers
```

---

## Quick start — client

```dart
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

Future<void> main() async {
  final client = await Client.tcp(host: 'example.com', port: 5222);

  client.events.on('online', (Object? _, [Object? __]) {
    print('online as ${client.jid}');
  });

  client.connection.events.on('stanza', (Object? e, [Object? __]) {
    if (e is Element && e.name == 'message') {
      print('<< ${e.getChildText('body')}');
    }
  });

  await client.start(
    jid: parseJid('alice@example.com'),
    password: 'secret',
    startTls: true,
  );

  await client.send(
    Element('message', {'to': 'bob@example.com', 'type': 'chat'})
      ..c('body').t('hi'),
  );
}
```

`Client.tcp({host, port})` dials a plain TCP socket and wraps it in a
`Connection`. `Client.connectTcp(...)` is a higher-level convenience
that additionally follows `<see-other-host/>` stream-error redirects
(RFC 6120 §4.9.3.16).

By default the client pre-registers **SCRAM-SHA-256 > SCRAM-SHA-1 >
PLAIN** in that preference order. Add or remove mechanisms via
`client.saslFactory.register(...)` / `unregister(name)` before calling
`start`.

### IQ requests

```dart
import 'package:xmppx_xml/xmppx_xml.dart';

// XEP-0199 ping
final pong = await client.iqCaller.get(
  'example.com',
  Element('ping', {'xmlns': 'urn:xmpp:ping'}),
);

// roster get
final roster = await client.iqCaller.get(
  null,                                      // to == null → bare self
  Element('query', {'xmlns': 'jabber:iq:roster'}),
);
```

Note: `IqCaller.get/set`'s `to` argument is a `String?`, not a `JID`.

---

## Quick start — server

`xmppx_server` is a complete in-process XMPP server. Bring your own
`UserStore`; the in-memory variant accepts a `{user: password}` map.

```dart
import 'package:xmppx_server/xmppx_server.dart';

Future<void> main() async {
  final server = Server(
    domain: 'example.com',
    userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'secret'}),
    allowAnonymous: false,
  );

  await server.listen(host: '0.0.0.0', port: 5222);
  print('listening on ${server.port}');
}
```

Tests across the workspace use `port: 0` to pick a free ephemeral port,
then read it back from `server.port`.

### Built-in XEPs

`xmppx_server` ships in-tree implementations of:

| XEP | Title |
|-----|-------|
| 0012 | Last Activity |
| 0013 | Flexible Offline Message Retrieval |
| 0030 | Service Discovery |
| 0033 | Extended Stanza Addressing |
| 0045 | Multi-User Chat |
| 0049 | Private XML Storage |
| 0050 | Ad-Hoc Commands |
| 0054 | vcard-temp |
| 0059 | Result Set Management |
| 0060 | Publish-Subscribe |
| 0077 | In-Band Registration |
| 0079 | Advanced Message Processing |
| 0092 | Software Version |
| 0115 | Entity Capabilities |
| 0128 | Service Discovery Extensions |
| 0153 | vCard-Based Avatars |
| 0157 | Contact Addresses for XMPP Services |
| 0160 | Best Practices for Handling Offline Messages |
| 0163 | Personal Eventing Protocol |
| 0191 | Blocking Command |
| 0198 | Stream Management |
| 0199 | XMPP Ping |
| 0202 | Entity Time |
| 0203 | Delayed Delivery |
| 0215 | External Service Discovery |
| 0231 | Bits of Binary |
| 0237 | Roster Versioning |
| 0280 | Message Carbons |
| 0313 | Message Archive Management |
| 0317 | Hats |
| 0352 | Client State Indication |
| 0359 | Unique and Stable Stanza IDs |
| 0386 | Bind 2 |
| 0388 | Extensible SASL Profile (SASL2) |
| 0410 | MUC Self-Ping |
| 0421 | Anonymous unique occupant identifiers for MUCs |
| 0484 | Fast Authentication Streamlining Tokens |

Plus the RFC-level pieces: TLS / STARTTLS, SCRAM-SHA-1, SCRAM-SHA-256
(both with channel binding), roster (RFC 6121 §2 with pushes), s2s
dial-back and SASL EXTERNAL (RFC 6120 §5), see-other-host redirects,
auth-failure throttling, per-IP connection caps, and stream-resumption
under SM.

---

## Running tests

```powershell
dart pub get
dart test packages
```

The full sweep currently runs **350+ tests** across every package. A
single legacy `FakeServer` test in `xmppx_client` (PLAIN-auth restart)
is sensitive to a 3 s timer and may flake under load — it passes on
retry. All other tests must stay green.

### End-to-end against real servers

`packages/xmppx_client/test/public_server_test.dart` is opt-in. To run
it, set the gating environment variable in your shell:

```powershell
$env:XMPPX_E2E_PUBLIC = '1'
# optional override; defaults to anonymous.at
$env:XMPPX_E2E_ANON_HOST = 'your.anon.server'
dart test packages/xmppx_client/test/public_server_test.dart
```

For the authenticated variant, also set `XMPPX_E2E_HOST`,
`XMPPX_E2E_JID`, and `XMPPX_E2E_PASS`. **Remember to unset
`XMPPX_E2E_PUBLIC` before re-running the full sweep** — the variable
persists across `dart test` invocations within the same PowerShell
session.

---

## Differences from xmpp.js

* **Server**: xmppx ships a standalone server (`xmppx_server`) and
  s2s dialer (`xmppx_s2s`); xmpp.js is client + component only.
* **Reconnect**: `xmppx_reconnect` exposes the same API
  (`min`/`max`/`factor`/`maxAttempts`) but emits typed events through an
  `Emitter` instead of the JS `EventEmitter`.
* **`IqCaller.get/set` `to` is a `String?`**, not a `JID`. Pass
  `'example.com'`, not `parseJid('example.com')`.
* **SASL preference**: the Dart client pre-registers
  SCRAM-SHA-256 > SCRAM-SHA-1 > PLAIN by default. Registration order
  on `SaslFactory` *is* preference order.
* **`xmppx_sasl` empty-response wire form** uses `=` (RFC 6120 §6.4.2)
  rather than empty text content; Prosody and other strict servers
  reject the latter as malformed.
* **`xmppx_uri`** is a Dart-only convenience port of XEP-0147 with no
  external dependencies beyond `xmppx_jid`.
* **`xmppx_time`** uses Dart's native sign convention for
  `DateTime.timeZoneOffset` (positive east of UTC), opposite to JS
  `getTimezoneOffset()`.

---

## License

See individual package `LICENSE` files. Original xmpp.js is ISC
licensed; the xmppx port retains the same terms for ported code.
