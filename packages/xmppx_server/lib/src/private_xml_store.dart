import 'package:xmppx_xml/xmppx_xml.dart';

/// In-memory private XML storage (XEP-0049). Each item is a child
/// element of `<query xmlns='jabber:iq:private'/>` keyed by its own
/// `(name, xmlns)` tuple within an owner's bare JID.
abstract class PrivateXmlStore {
  /// Fetch the stored element for `(name, xmlns)`, or null.
  Element? get(String bareJid, String name, String xmlns);

  /// Replace the stored element for `(item.name, item.xmlns)`.
  void put(String bareJid, Element item);

  factory PrivateXmlStore.inMemory() = _InMemoryPrivateXmlStore;
}

class _InMemoryPrivateXmlStore implements PrivateXmlStore {
  final Map<String, Map<String, Element>> _store = {};

  String _key(String name, String xmlns) => '$name|$xmlns';

  @override
  Element? get(String bareJid, String name, String xmlns) {
    return _store[bareJid]?[_key(name, xmlns)];
  }

  @override
  void put(String bareJid, Element item) {
    final xmlns = item.attrs['xmlns'] ?? '';
    final m = _store.putIfAbsent(bareJid, () => {});
    m[_key(item.name, xmlns)] = item;
  }
}
