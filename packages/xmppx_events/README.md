# xmppx_events

Lightweight event-emitter + Future helpers used across xmppx. Dart
port of
[`@xmpp/events`](https://github.com/xmppjs/xmpp.js/tree/main/packages/events).

## Emitter

```dart
import 'package:xmppx_events/xmppx_events.dart';

final ev = Emitter();
ev.on('hello', (Object? name, [Object? _]) => print('hi $name'));
ev.emit('hello', 'world');     // -> hi world

void listener(Object? a, [Object? b]) {}
ev.on('tick', listener);
ev.off('tick', listener);

ev.once('ready', (Object? _, [Object? __]) => print('one-shot'));
ev.emit('ready');
ev.emit('ready');              // listener has been removed
```

Dispatch tolerates handlers declared with one *or* two positional
parameters — the emitter falls back to a single-arg call when the
listener arity is one. This matches xmpp.js's `(value, value2) =>`
flexibility.

## Future helpers

```dart
import 'package:xmppx_events/xmppx_events.dart';

await delay(const Duration(milliseconds: 100));

final answer = await timeout(
  someFuture,
  const Duration(seconds: 5),
);
```

`timeout` rejects with `TimeoutException` when the deadline passes;
`delay` resolves after the given `Duration`.

## License

ISC — see [LICENSE](LICENSE).
