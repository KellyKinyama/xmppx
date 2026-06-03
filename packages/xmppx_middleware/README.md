# xmppx_middleware

Koa-style incoming/outgoing stanza pipeline for XMPP entities.
Port of `@xmpp/middleware`.

```dart
import 'package:xmppx_middleware/xmppx_middleware.dart';

final mw = Middleware(entity);
mw.use((ctx, next) async {
  // inspect or mutate ctx.stanza
  await next();
});
```

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/middleware, ported to Dart by the xmppx authors.
