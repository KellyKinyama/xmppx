import 'package:xmppx_xml/xmppx_xml.dart';

import 'namespaces.dart';

/// Per-user offline message store (XEP-0160). Messages addressed to a
/// bare JID with no online resources are queued; the queue is drained
/// when that user's next resource sends initial available presence.
abstract class OfflineStore {
  /// Append [message] for recipient's bare JID.
  void enqueue(String bareJid, Element message);

  /// Remove and return all messages queued for [bareJid].
  List<Element> drain(String bareJid);

  /// Discard the queue for [bareJid] without delivering (XEP-0013 flush).
  void clear(String bareJid);

  factory OfflineStore.inMemory() = _InMemoryOfflineStore;
}

class _InMemoryOfflineStore implements OfflineStore {
  final Map<String, List<Element>> _queues = {};

  @override
  void enqueue(String bareJid, Element message) {
    // Stamp with XEP-0203 delay so the client knows it's a stored message.
    final stamped = _withDelay(message);
    _queues.putIfAbsent(bareJid, () => []).add(stamped);
  }

  @override
  List<Element> drain(String bareJid) {
    final out = _queues.remove(bareJid);
    return out ?? const [];
  }

  @override
  void clear(String bareJid) => _queues.remove(bareJid);

  static Element _withDelay(Element msg) {
    if (msg.getChild('delay', nsOfflineDelay) != null) return msg;
    msg.c('delay', {
      'xmlns': nsOfflineDelay,
      'stamp': DateTime.now().toUtc().toIso8601String(),
    });
    return msg;
  }
}
