import 'package:xmppx_xml/xmppx_xml.dart';

/// XEP-0163 Personal Eventing Protocol (PEP) storage: per-owner,
/// per-node retained items.
///
/// This is a minimal MVP store that keeps the latest item(s) per
/// (owner, node). Items are stored as the raw payload [Element]
/// (the child of `<item/>`, e.g. `<tune/>`, `<geoloc/>`).
abstract class PepStore {
  /// Publish [payload] under [node] for [ownerBare], using [itemId]
  /// (caller mints one if the client did not supply one). The previous
  /// item with the same id (if any) is replaced. Returns the [itemId].
  String publish({
    required String ownerBare,
    required String node,
    required String itemId,
    required Element payload,
  });

  /// Return the latest items for ([ownerBare], [node]), oldest-first,
  /// optionally capped by [max]. Empty list if the node has no items
  /// or does not exist.
  List<PepItem> items({
    required String ownerBare,
    required String node,
    int? max,
  });

  /// Remove a single item (returns true if it existed). Used by retract.
  bool retract({
    required String ownerBare,
    required String node,
    required String itemId,
  });

  /// Remove every item from [node] but keep the node itself. Returns
  /// true if the node existed.
  bool purge({required String ownerBare, required String node});

  /// Delete [node] entirely. Returns true if it existed.
  bool deleteNode({required String ownerBare, required String node});

  /// All node names ever published-to by [ownerBare].
  List<String> nodes(String ownerBare);

  /// In-memory store.
  factory PepStore.inMemory() = _InMemoryPepStore;
}

class PepItem {
  PepItem({required this.id, required this.payload});
  final String id;
  final Element payload;
}

class _InMemoryPepStore implements PepStore {
  // owner → node → list<PepItem> (most-recent last).
  final Map<String, Map<String, List<PepItem>>> _data = {};

  // PEP per-node retention cap. Keep small for MVP.
  static const int _maxRetained = 16;

  @override
  String publish({
    required String ownerBare,
    required String node,
    required String itemId,
    required Element payload,
  }) {
    final byNode = _data.putIfAbsent(ownerBare, () => {});
    final list = byNode.putIfAbsent(node, () => <PepItem>[]);
    list.removeWhere((e) => e.id == itemId);
    list.add(PepItem(id: itemId, payload: payload));
    while (list.length > _maxRetained) {
      list.removeAt(0);
    }
    return itemId;
  }

  @override
  List<PepItem> items({
    required String ownerBare,
    required String node,
    int? max,
  }) {
    final list = _data[ownerBare]?[node];
    if (list == null || list.isEmpty) return const [];
    if (max == null || max >= list.length) return List.of(list);
    return list.sublist(list.length - max);
  }

  @override
  bool retract({
    required String ownerBare,
    required String node,
    required String itemId,
  }) {
    final list = _data[ownerBare]?[node];
    if (list == null) return false;
    final before = list.length;
    list.removeWhere((e) => e.id == itemId);
    return list.length != before;
  }

  @override
  bool purge({required String ownerBare, required String node}) {
    final list = _data[ownerBare]?[node];
    if (list == null) return false;
    list.clear();
    return true;
  }

  @override
  bool deleteNode({required String ownerBare, required String node}) {
    final byNode = _data[ownerBare];
    if (byNode == null) return false;
    return byNode.remove(node) != null;
  }

  @override
  List<String> nodes(String ownerBare) =>
      List<String>.of(_data[ownerBare]?.keys ?? const []);
}
