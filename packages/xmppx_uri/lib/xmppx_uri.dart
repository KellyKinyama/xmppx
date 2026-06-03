/// XEP-0147 XMPP URI Scheme Query Components.
///
/// Parses `xmpp:` URIs of either form:
///
///   xmpp:JID[?action[;param=value...]]
///   xmpp://AUTH/JID[?action[;param=value...]]
///
/// The authority form lets a client say "use the account at AUTH to
/// act on PATH". Most generated links are the simpler `xmpp:JID?...`.
library xmppx_uri;

export 'src/uri.dart' show XmppUri, XmppUriQuery, parseXmppUri;
