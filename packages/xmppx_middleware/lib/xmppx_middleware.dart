/// Koa-style stanza middleware pipeline.
///
/// Each middleware is `(Context ctx, Next next) -> Future<Element?>`.
/// Returning a non-null [Element] from any middleware short-circuits the
/// chain and the value becomes the reply to send back to the peer (for
/// inbound stanzas) or the transformed stanza to forward (for outbound).
library;

export 'src/context.dart';
export 'src/compose.dart';
export 'src/middleware.dart';
