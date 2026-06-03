import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Session namespace from RFC 3921 (made optional by RFC 6121).
const String nsSession = 'urn:ietf:params:xml:ns:xmpp-session';

/// Hook session establishment into feature negotiation.
///
/// If the server advertises `<session/>` *without* `<optional/>`, send
/// `<iq type='set'><session/></iq>` and continue with `next()`. Otherwise
/// skip (modern servers mark it optional).
void installSessionEstablishment({
  required StreamFeatures streamFeatures,
  required IqCaller iqCaller,
}) {
  streamFeatures.use('session', nsSession, (ctx, next, feature) async {
    if (feature.getChild('optional') != null) return next();
    await iqCaller.set(null, Element('session', {'xmlns': nsSession}));
    return next();
  });
}
