import 'package:xmppx_xml/xmppx_xml.dart';

/// In-memory vCard-temp store (XEP-0054). vCards are opaque XML elements
/// owned by a bare JID; anyone may query, but only the owner may set.
abstract class VCardStore {
  /// Fetch the vCard for [bareJid], or null if none has been set.
  Element? get(String bareJid);

  /// Replace the stored vCard for [bareJid].
  void put(String bareJid, Element vcard);

  factory VCardStore.inMemory() = _InMemoryVCardStore;
}

class _InMemoryVCardStore implements VCardStore {
  final Map<String, Element> _cards = {};

  @override
  Element? get(String bareJid) => _cards[bareJid];

  @override
  void put(String bareJid, Element vcard) => _cards[bareJid] = vcard;
}
