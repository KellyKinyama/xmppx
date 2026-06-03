/// Per-user pending inbound presence-subscription requests (RFC 6121
/// §3.1.3). When the contact is offline at the moment the request
/// arrives, the server must record it and re-deliver on the contact's
/// next available presence. The record is held until the contact
/// answers with `subscribed` / `unsubscribed`.
abstract class PendingSubscriptionsStore {
  /// Record a pending subscription request from [requesterBare] to
  /// [contactBare]. Idempotent: re-adding the same pair is a no-op.
  void add(String contactBare, String requesterBare);

  /// Remove a pending request (e.g. on answer).
  void remove(String contactBare, String requesterBare);

  /// All requesters with an outstanding subscription request to
  /// [contactBare]. Order is insertion order. Caller must NOT mutate.
  List<String> pending(String contactBare);

  factory PendingSubscriptionsStore.inMemory() =
      _InMemoryPendingSubscriptionsStore;
}

class _InMemoryPendingSubscriptionsStore implements PendingSubscriptionsStore {
  final Map<String, List<String>> _byContact = {};

  @override
  void add(String contactBare, String requesterBare) {
    final list = _byContact.putIfAbsent(contactBare, () => []);
    if (!list.contains(requesterBare)) list.add(requesterBare);
  }

  @override
  void remove(String contactBare, String requesterBare) {
    final list = _byContact[contactBare];
    if (list == null) return;
    list.remove(requesterBare);
    if (list.isEmpty) _byContact.remove(contactBare);
  }

  @override
  List<String> pending(String contactBare) =>
      _byContact[contactBare] ?? const [];
}
