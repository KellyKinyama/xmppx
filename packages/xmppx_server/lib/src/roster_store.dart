import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// RFC 6121 subscription state of one roster item.
enum Subscription {
  /// Neither side is subscribed.
  none,

  /// User has sent the contact a subscription request, awaiting reply.
  to,

  /// Contact has subscribed to the user's presence.
  from,

  /// Bidirectional subscription.
  both,
}

extension SubscriptionWire on Subscription {
  String get wire => switch (this) {
    Subscription.none => 'none',
    Subscription.to => 'to',
    Subscription.from => 'from',
    Subscription.both => 'both',
  };

  static Subscription parse(String? s) => switch (s) {
    'to' => Subscription.to,
    'from' => Subscription.from,
    'both' => Subscription.both,
    _ => Subscription.none,
  };
}

/// One entry in an owner's roster.
class RosterItem {
  RosterItem({
    required this.jid,
    this.name,
    this.subscription = Subscription.none,
    this.askSubscribe = false,
    Iterable<String>? groups,
  }) : groups = List.of(groups ?? const <String>[]);

  /// Contact bare JID.
  final JID jid;
  String? name;
  Subscription subscription;

  /// RFC 6121 §2.1.2.2: roster item carries `ask='subscribe'` while the
  /// owner has an outstanding outbound subscription request that the
  /// contact has neither approved (subscribed) nor denied (unsubscribed).
  bool askSubscribe;
  final List<String> groups;

  Element toXml() {
    final el = Element('item', {
      'jid': jid.toString(),
      'subscription': subscription.wire,
    });
    if (askSubscribe) el.attrs['ask'] = 'subscribe';
    final n = name;
    if (n != null && n.isNotEmpty) el.attrs['name'] = n;
    for (final g in groups) {
      el.c('group').t(g);
    }
    return el;
  }
}

/// Pluggable roster persistence. Today: in-memory only.
abstract class RosterStore {
  List<RosterItem> get(String ownerBare);
  RosterItem? getItem(String ownerBare, String contactBare);
  void put(String ownerBare, RosterItem item);
  bool remove(String ownerBare, String contactBare);

  /// XEP-0237 roster version for an account; monotonically increases
  /// with each successful `put` or `remove`. Empty roster is `"0"`.
  String version(String ownerBare);

  factory RosterStore.inMemory() => _InMemoryRosterStore();
}

class _InMemoryRosterStore implements RosterStore {
  final Map<String, Map<String, RosterItem>> _store = {};
  final Map<String, int> _ver = {};

  @override
  List<RosterItem> get(String ownerBare) =>
      _store[ownerBare]?.values.toList() ?? <RosterItem>[];

  @override
  RosterItem? getItem(String ownerBare, String contactBare) =>
      _store[ownerBare]?[contactBare];

  @override
  void put(String ownerBare, RosterItem item) {
    final m = _store.putIfAbsent(ownerBare, () => {});
    m[item.jid.bare().toString()] = item;
    _ver[ownerBare] = (_ver[ownerBare] ?? 0) + 1;
  }

  @override
  bool remove(String ownerBare, String contactBare) {
    final m = _store[ownerBare];
    if (m == null) return false;
    final removed = m.remove(contactBare) != null;
    if (removed) _ver[ownerBare] = (_ver[ownerBare] ?? 0) + 1;
    return removed;
  }

  @override
  String version(String ownerBare) => (_ver[ownerBare] ?? 0).toString();
}
