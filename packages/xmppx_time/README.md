# xmppx_time

Date / time formatting helpers for XMPP — Dart port of
[`@xmpp/time`](https://github.com/xmppjs/xmpp.js/tree/main/packages/time).
Implements the wire formats used by
[XEP-0082](https://xmpp.org/extensions/xep-0082.html) and
[XEP-0202](https://xmpp.org/extensions/xep-0202.html).

## API

```dart
import 'package:xmppx_time/xmppx_time.dart';

xmppDateTime();                        // "2026-06-03T12:34:56Z" (UTC, now)
xmppDateTime(DateTime.utc(2024,6,15)); // "2024-06-15T00:00:00Z"
xmppDate(DateTime.utc(2024,6,15,12));  // "2024-06-15"
xmppTime(DateTime.utc(2024,6,15,12));  // "12:00:00Z"
xmppOffset();                          // "+02:00" or "-05:00"
```

All `DateTime` arguments are optional; omitting them uses
`DateTime.now()`.

## Notes

* `xmppDateTime` always emits UTC (`Z` suffix) and truncates to whole
  seconds (no fractional component), matching XEP-0082 §4.
* `xmppOffset` reports the **local** timezone offset using Dart's
  native sign convention (`DateTime.timeZoneOffset` is positive east
  of UTC) — opposite to JavaScript's `Date.getTimezoneOffset()`. The
  formatted sign is therefore taken directly from the offset, not
  flipped.
