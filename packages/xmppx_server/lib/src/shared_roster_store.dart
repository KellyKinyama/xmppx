// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Shared roster groups (Openfire-style admin feature). An administrator
// defines named groups (e.g. "employees", "support") with member bare
// JIDs. The server treats every member of a group as if every other
// member already had a `subscription='both'` roster entry tagged with
// the group's display name: roster queries surface them, and presence
// is broadcast to/from them without requiring an explicit subscribe.

import 'roster_store.dart';

import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;

/// Listener invoked whenever group membership changes. [affected] is
/// the union of {added or removed jid} ∪ {existing members}, i.e. every
/// account whose effective roster just changed and may need a push.
typedef SharedRosterListener = void Function(Set<String> affected);

abstract class SharedRosterStore {
  /// Names of every group [bareJid] belongs to.
  Iterable<String> groupsOf(String bareJid);

  /// Bare JIDs of every member of [groupName].
  Iterable<String> membersOf(String groupName);

  /// Human-readable name of [groupName], used as the roster group tag.
  String displayNameOf(String groupName);

  void setDisplayName(String groupName, String displayName);

  /// Add [bareJid] to [groupName]. Listener fires with the union of
  /// existing members + [bareJid].
  void addMember(String groupName, String bareJid);

  /// Remove [bareJid] from [groupName]. Listener fires with the union
  /// of remaining members + [bareJid] (they all lose the entry).
  void removeMember(String groupName, String bareJid);

  /// Effective roster items for [ownerBare]: one virtual entry per
  /// fellow member across all of owner's groups (excluding owner).
  /// Subscription is always [Subscription.both]. Group tags are the
  /// union of display names of every shared group that links the pair.
  List<RosterItem> effectiveItemsFor(String ownerBare);

  void addListener(SharedRosterListener l);

  factory SharedRosterStore.inMemory() = _InMemorySharedRosterStore;
}

class _InMemorySharedRosterStore implements SharedRosterStore {
  final Map<String, Set<String>> _members = {};
  final Map<String, String> _displayNames = {};
  final List<SharedRosterListener> _listeners = [];

  @override
  Iterable<String> groupsOf(String bareJid) =>
      _members.entries.where((e) => e.value.contains(bareJid)).map((e) => e.key);

  @override
  Iterable<String> membersOf(String groupName) =>
      _members[groupName] ?? const <String>[];

  @override
  String displayNameOf(String groupName) =>
      _displayNames[groupName] ?? groupName;

  @override
  void setDisplayName(String groupName, String displayName) {
    _displayNames[groupName] = displayName;
  }

  @override
  void addMember(String groupName, String bareJid) {
    final m = _members.putIfAbsent(groupName, () => <String>{});
    final affected = <String>{...m, bareJid};
    m.add(bareJid);
    _notify(affected);
  }

  @override
  void removeMember(String groupName, String bareJid) {
    final m = _members[groupName];
    if (m == null || !m.contains(bareJid)) return;
    final affected = <String>{...m};
    m.remove(bareJid);
    _notify(affected);
  }

  @override
  List<RosterItem> effectiveItemsFor(String ownerBare) {
    final peers = <String, Set<String>>{}; // peerJid → group displayNames
    for (final group in groupsOf(ownerBare)) {
      final dn = displayNameOf(group);
      for (final m in membersOf(group)) {
        if (m == ownerBare) continue;
        peers.putIfAbsent(m, () => <String>{}).add(dn);
      }
    }
    return peers.entries
        .map((e) => RosterItem(
              jid: parseJid(e.key),
              subscription: Subscription.both,
              groups: e.value.toList()..sort(),
            ))
        .toList();
  }

  @override
  void addListener(SharedRosterListener l) => _listeners.add(l);

  void _notify(Set<String> affected) {
    for (final l in List.of(_listeners)) {
      l(affected);
    }
  }
}
