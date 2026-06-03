import 'dart:async';

import 'package:xmppx_xml/xmppx_xml.dart';

import 'context.dart';

/// Signal for the next middleware in the chain. Returns the reply produced
/// downstream (or null if none).
typedef Next = Future<Element?> Function();

/// A middleware function. May return an [Element] (reply) or null.
typedef MiddlewareFn = FutureOr<Element?> Function(Context ctx, Next next);

/// Compose a list of [MiddlewareFn] into a single function, Koa-style.
///
/// Guarantees: each middleware's `next()` may only be invoked once;
/// double-invocation raises [StateError].
MiddlewareFn compose(List<MiddlewareFn> chain) {
  return (Context ctx, Next finalNext) {
    var lastIndex = -1;
    Future<Element?> dispatch(int i) async {
      if (i <= lastIndex) {
        throw StateError('next() called multiple times');
      }
      lastIndex = i;
      if (i == chain.length) {
        final r = finalNext();
        return r;
      }
      final fn = chain[i];
      return await fn(ctx, () => dispatch(i + 1));
    }

    return dispatch(0);
  };
}
