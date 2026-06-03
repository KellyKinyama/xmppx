// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

import 'push_registration.dart';

/// Backing store for XEP-0357 push registrations. Implementations may be
/// in-memory (testing) or SQLite/Postgres-backed for production.
abstract class PushStore {
  factory PushStore.inMemory() = _InMemoryPushStore;

  /// All registrations currently active for `userBare`.
  List<PushRegistration> listFor(String userBare);

  /// Add a registration (or replace any prior one with the same
  /// `(appServer, node)` triple for this user — XEP-0357 §6.2 says
  /// re-enabling overrides).
  void put(PushRegistration reg);

  /// Remove a single registration. If `node` is null, remove every
  /// registration on `appServer` for this user.
  void remove({
    required String userBare,
    required String appServer,
    String? node,
  });

  /// Remove every registration belonging to `userBare` (e.g. when the
  /// account is deleted).
  void removeAll(String userBare);
}

class _InMemoryPushStore implements PushStore {
  final Map<String, List<PushRegistration>> _byUser = {};

  @override
  List<PushRegistration> listFor(String userBare) =>
      List.unmodifiable(_byUser[userBare] ?? const []);

  @override
  void put(PushRegistration reg) {
    final list = _byUser.putIfAbsent(reg.userBare, () => []);
    list.removeWhere(
      (r) => r.appServer == reg.appServer && r.node == reg.node,
    );
    list.add(reg);
  }

  @override
  void remove({
    required String userBare,
    required String appServer,
    String? node,
  }) {
    final list = _byUser[userBare];
    if (list == null) return;
    list.removeWhere(
      (r) => r.appServer == appServer && (node == null || r.node == node),
    );
    if (list.isEmpty) _byUser.remove(userBare);
  }

  @override
  void removeAll(String userBare) => _byUser.remove(userBare);
}
