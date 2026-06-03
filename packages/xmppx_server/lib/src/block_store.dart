/// XEP-0191 simple blocking storage: per bare-JID set of blocked bare JIDs.
abstract class BlockStore {
  /// Snapshot of blocked bare JIDs for [ownerBare].
  Set<String> list(String ownerBare);

  /// Add [targets] to [ownerBare]'s block list. Returns the JIDs actually
  /// inserted (i.e. excluding ones already blocked).
  Set<String> block(String ownerBare, Iterable<String> targets);

  /// Remove [targets] from [ownerBare]'s list. If [targets] is empty,
  /// clear all. Returns the JIDs actually removed.
  Set<String> unblock(String ownerBare, Iterable<String> targets);

  /// True iff [target] (bare JID) is in [ownerBare]'s block list.
  bool isBlocked(String ownerBare, String target);

  factory BlockStore.inMemory() = _InMemoryBlockStore;
}

class _InMemoryBlockStore implements BlockStore {
  final Map<String, Set<String>> _by = {};

  @override
  Set<String> list(String ownerBare) =>
      Set.unmodifiable(_by[ownerBare] ?? const <String>{});

  @override
  Set<String> block(String ownerBare, Iterable<String> targets) {
    final s = _by.putIfAbsent(ownerBare, () => <String>{});
    final added = <String>{};
    for (final t in targets) {
      if (s.add(t)) added.add(t);
    }
    return added;
  }

  @override
  Set<String> unblock(String ownerBare, Iterable<String> targets) {
    final s = _by[ownerBare];
    if (s == null) return const <String>{};
    final list = targets.toList();
    if (list.isEmpty) {
      final all = Set<String>.of(s);
      s.clear();
      return all;
    }
    final removed = <String>{};
    for (final t in list) {
      if (s.remove(t)) removed.add(t);
    }
    return removed;
  }

  @override
  bool isBlocked(String ownerBare, String target) =>
      _by[ownerBare]?.contains(target) ?? false;
}
