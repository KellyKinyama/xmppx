import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Context handed to every middleware. Holds the stanza plus pre-parsed
/// addressing and type metadata.
class Context {
  Context(this.stanza)
    : name = stanza.name,
      id = stanza.attrs['id'] ?? '',
      type = _defaultType(stanza);

  final Element stanza;
  final String name;
  final String id;
  final String type;

  JID? from;
  JID? to;

  /// Convenience accessors (delegated to `from`).
  String get local => from?.local ?? '';
  String get domain => from?.domain ?? '';
  String get resource => from?.resource ?? '';

  /// Slot for upstream handlers to attach a parsed payload (e.g. iq child).
  Element? element;

  static String _defaultType(Element s) {
    final t = s.attrs['type'] ?? '';
    if (t.isNotEmpty) return t;
    switch (s.name) {
      case 'message':
        return 'normal';
      case 'presence':
        return 'available';
      default:
        return '';
    }
  }
}

/// Inbound context — `from` is the peer, `to` is us.
class IncomingContext extends Context {
  IncomingContext(super.stanza, {JID? ourJid, String? ourDomain}) {
    final toAttr = stanza.attrs['to'] ?? ourJid?.toString();
    final fromAttr = stanza.attrs['from'] ?? ourDomain;
    if (toAttr != null && toAttr.isNotEmpty) to = parseJid(toAttr);
    if (fromAttr != null && fromAttr.isNotEmpty) from = parseJid(fromAttr);
  }
}

/// Outbound context — `from` is us, `to` is the peer. The address
/// helpers reflect the *peer* (matches xmpp.js semantics).
class OutgoingContext extends Context {
  OutgoingContext(super.stanza, {JID? ourJid, String? ourDomain}) {
    final fromAttr = stanza.attrs['from'] ?? ourJid?.toString();
    final toAttr = stanza.attrs['to'] ?? ourDomain;
    if (fromAttr != null && fromAttr.isNotEmpty) from = parseJid(fromAttr);
    if (toAttr != null && toAttr.isNotEmpty) to = parseJid(toAttr);
  }

  @override
  String get local => to?.local ?? '';
  @override
  String get domain => to?.domain ?? '';
  @override
  String get resource => to?.resource ?? '';
}
