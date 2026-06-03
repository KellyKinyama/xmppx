import 'dart:async';

import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _stanzasNs = 'urn:ietf:params:xml:ns:xmpp-stanzas';

/// Build a `<error type="..."><condition xmlns="urn:..."/></error>` payload.
Element stanzaErrorElement(String type, String condition) {
  return Element('error', {'type': type})..c(condition, {'xmlns': _stanzasNs});
}

/// Handler signature for IQ routes. Return one of:
/// * a non-error [Element] — wrapped as `<iq type="result">…</iq>` child;
/// * an [Element] whose name is `error` — wrapped as `<iq type="error">…</iq>`;
/// * `null` — replies with `service-unavailable`.
typedef IqHandler = FutureOr<Element?> Function(Context ctx);

/// Server-side IQ dispatcher. Registers `get`/`set` handlers keyed by the
/// payload's `(name, xmlns)` and synthesises the iq reply envelope.
class IqCallee {
  IqCallee({required Middleware middleware}) {
    middleware.use(_dispatch);
  }

  final List<_Route> _routes = [];

  void get(String ns, String name, IqHandler handler) {
    _routes.add(_Route('get', ns, name, handler));
  }

  void set(String ns, String name, IqHandler handler) {
    _routes.add(_Route('set', ns, name, handler));
  }

  Future<Element?> _dispatch(Context ctx, Next next) async {
    if (ctx.name != 'iq') return next();
    final t = ctx.type;
    if (t == 'result' || t == 'error') return next();
    if (t != 'get' && t != 'set') {
      return _replyError(
        ctx.stanza,
        stanzaErrorElement('modify', 'bad-request'),
      );
    }

    final kids = ctx.stanza.childElements.toList();
    if (kids.length != 1) {
      return _replyError(
        ctx.stanza,
        stanzaErrorElement('modify', 'bad-request'),
      );
    }
    final child = kids[0];
    ctx.element = child;
    final childNs = child.attrs['xmlns'];

    for (final r in _routes) {
      if (r.type != t) continue;
      if (r.name != child.name) continue;
      if (r.ns != childNs) continue;
      Element? reply;
      try {
        reply = await r.handler(ctx);
      } catch (_) {
        return _replyError(
          ctx.stanza,
          stanzaErrorElement('cancel', 'internal-server-error'),
        );
      }
      if (reply == null) {
        return _replyError(
          ctx.stanza,
          stanzaErrorElement('cancel', 'service-unavailable'),
        );
      }
      if (reply.name == 'error') {
        return _replyError(ctx.stanza, reply);
      }
      return _replyResult(ctx.stanza, reply);
    }

    // No route matched.
    return _replyError(
      ctx.stanza,
      stanzaErrorElement('cancel', 'service-unavailable'),
    );
  }

  Element _replyEnvelope(Element stanza) {
    return Element('iq', {
      if (stanza.attrs['from'] != null) 'to': stanza.attrs['from']!,
      if (stanza.attrs['to'] != null) 'from': stanza.attrs['to']!,
      if (stanza.attrs['id'] != null) 'id': stanza.attrs['id']!,
    });
  }

  Element _replyResult(Element stanza, Element payload) {
    final reply = _replyEnvelope(stanza)..attrs['type'] = 'result';
    reply.appendChild(payload);
    return reply;
  }

  Element _replyError(Element stanza, Element errorEl) {
    final reply = _replyEnvelope(stanza)..attrs['type'] = 'error';
    // include the original payload for context (per RFC 6120 §8.3.1)
    for (final c in stanza.childElements) {
      reply.appendChild(c);
    }
    reply.appendChild(errorEl);
    return reply;
  }
}

class _Route {
  _Route(this.type, this.ns, this.name, this.handler);
  final String type;
  final String ns;
  final String name;
  final IqHandler handler;
}
