import 'dart:async';

import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Bind namespace from RFC 6120.
const String nsBind = 'urn:ietf:params:xml:ns:xmpp-bind';

/// Resolves the client's preferred resource at bind time, or `null` to let
/// the server allocate one.
typedef ResourceProvider = FutureOr<String?> Function();

/// Hook called once binding completes with the server-assigned full JID.
typedef OnBound = FutureOr<void> Function(JID jid);

Element _bindElement(String? resource) {
  final el = Element('bind', {'xmlns': nsBind});
  if (resource != null && resource.isNotEmpty) {
    el.c('resource').t(resource);
  }
  return el;
}

/// Send `<iq type='set'><bind .../></iq>` and return the server-assigned
/// full JID.
Future<JID> bind({required IqCaller iqCaller, String? resource}) async {
  final bindEl = await iqCaller.set(null, _bindElement(resource));
  if (bindEl == null) {
    throw StateError('bind: server response missing <bind/>');
  }
  final jidText = bindEl.getChildText('jid');
  if (jidText == null) {
    throw StateError('bind: server response missing <jid/>');
  }
  return parseJid(jidText);
}

/// Wire resource binding into stream feature negotiation.
///
/// When the server advertises `<bind/>`, run [bind], hand the resulting
/// JID to [onBound], and continue feature negotiation via `next()`.
void installResourceBinding({
  required StreamFeatures streamFeatures,
  required IqCaller iqCaller,
  ResourceProvider? resource,
  OnBound? onBound,
}) {
  streamFeatures.use('bind', nsBind, (ctx, next, feature) async {
    final r = resource == null ? null : await resource();
    final jid = await bind(iqCaller: iqCaller, resource: r);
    if (onBound != null) await onBound(jid);
    return next();
  });
}
