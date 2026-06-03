import 'dart:async';

import 'package:xmppx_error/xmppx_error.dart';
import 'package:xmppx_id/xmppx_id.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Issues `iq get`/`iq set` requests and resolves the matching reply.
///
/// Hooks into a [Middleware] so it sees every inbound iq result/error and
/// can correlate it by `id`.
class IqCaller {
  IqCaller({
    required Middleware middleware,
    required Future<void> Function(Element stanza) send,
  }) : _send = send {
    middleware.use(_route);
  }

  final Future<void> Function(Element stanza) _send;
  final Map<String, Completer<Element>> _pending = {};

  Future<Element?> _route(Context ctx, Next next) {
    if (ctx.name != 'iq') return next();
    final t = ctx.type;
    if (t != 'result' && t != 'error') return next();
    final pending = _pending.remove(ctx.id);
    if (pending == null) return next();
    if (t == 'error') {
      final err = ctx.stanza.getChild('error');
      pending.completeError(
        err != null
            ? StanzaError.fromStanzaError(err)
            : XmppError('undefined-condition'),
      );
    } else {
      pending.complete(ctx.stanza);
    }
    return Future.value(null);
  }

  /// Send [stanza] and resolve when a matching reply arrives.
  Future<Element> request(
    Element stanza, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    var id = stanza.attrs['id'];
    if (id == null || id.isEmpty) {
      id = stanzaId();
      stanza.attrs['id'] = id;
    }
    final c = Completer<Element>();
    _pending[id] = c;
    try {
      await _send(stanza);
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }
    try {
      return await c.future.timeout(timeout);
    } catch (_) {
      _pending.remove(id);
      rethrow;
    }
  }

  /// Helper: send `iq get` carrying [payload] and return the matching child.
  Future<Element?> get(
    String? to,
    Element payload, {
    Duration timeout = const Duration(seconds: 30),
  }) {
    return _childRequest('get', to, payload, timeout: timeout);
  }

  /// Helper: send `iq set` carrying [payload] and return the matching child.
  Future<Element?> set(
    String? to,
    Element payload, {
    Duration timeout = const Duration(seconds: 30),
  }) {
    return _childRequest('set', to, payload, timeout: timeout);
  }

  Future<Element?> _childRequest(
    String type,
    String? to,
    Element payload, {
    required Duration timeout,
  }) async {
    final iq = Element('iq', {'type': type, if (to != null) 'to': to})
      ..appendChild(payload);
    final reply = await request(iq, timeout: timeout);
    final ns = payload.attrs['xmlns'];
    return reply.getChild(payload.name, ns);
  }
}
