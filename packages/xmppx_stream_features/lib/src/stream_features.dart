import 'dart:async';

import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Stream namespace from RFC 6120.
const String nsStream = 'http://etherx.jabber.org/streams';

/// Handler invoked when a matching feature is offered by the peer.
///
/// `next` is the Koa-style middleware continuation. Most handlers will not
/// call it (they fully handle the feature), but a handler that decides the
/// feature is not applicable in the current state may forward to other
/// registered handlers via `next()`.
typedef FeatureHandler =
    FutureOr<Element?> Function(
      IncomingContext ctx,
      Next next,
      Element feature,
    );

/// Registry that maps `<feature-name xmlns='...'/>` advertisements to
/// handlers.
///
/// Mirrors `@xmpp/stream-features`: handlers run in registration order; the
/// first matching one wins. Non-feature incoming stanzas fall through.
class StreamFeatures {
  StreamFeatures({required this.middleware});

  final Middleware middleware;

  /// Register [handler] for `<name xmlns='ns'/>` inside `<stream:features>`.
  void use(String name, String ns, FeatureHandler handler) {
    middleware.use((ctx, next) {
      if (ctx is! IncomingContext) return next();
      final stanza = ctx.stanza;
      if (!stanza.isA('features', nsStream)) return next();
      final feature = stanza.getChild(name, ns);
      if (feature == null) return next();
      return handler(ctx, next, feature);
    });
  }
}
