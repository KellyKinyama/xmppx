import 'package:xmppx_xml/xmppx_xml.dart';

/// One entry in a user's MAM archive.
class ArchivedMessage {
  ArchivedMessage({
    required this.id,
    required this.timestamp,
    required this.fromBare,
    required this.toBare,
    required this.stanza,
  });

  final String id;
  final DateTime timestamp;
  final String fromBare;
  final String toBare;
  final Element stanza;
}

/// In-memory XEP-0313 v2 archive. Each owner sees only messages where
/// they are the sender or recipient. Optional `with` filter narrows to
/// the conversation with a specific bare JID.
abstract class MessageArchive {
  /// Append a copy of [stanza] to the owners' archives implied by
  /// [fromBare] and [toBare] (one or both). If [id] is non-null it is
  /// used as the archive entry id (e.g. the XEP-0359 stanza-id stamped
  /// by the server); otherwise the implementation mints a synthetic
  /// `mam-N` id.
  void archive({
    required String fromBare,
    required String toBare,
    required Element stanza,
    String? id,
  });

  /// Return chronologically-ordered entries visible to [ownerBare],
  /// optionally filtered to conversations involving [withBare].
  List<ArchivedMessage> query({required String ownerBare, String? withBare});

  factory MessageArchive.inMemory() = _InMemoryArchive;
}

class _InMemoryArchive implements MessageArchive {
  final Map<String, List<ArchivedMessage>> _byOwner = {};
  int _counter = 0;

  @override
  void archive({
    required String fromBare,
    required String toBare,
    required Element stanza,
    String? id,
  }) {
    final entry = ArchivedMessage(
      id: id ?? 'mam-${++_counter}',
      timestamp: DateTime.now().toUtc(),
      fromBare: fromBare,
      toBare: toBare,
      stanza: _clone(stanza),
    );
    _byOwner.putIfAbsent(fromBare, () => []).add(entry);
    if (toBare != fromBare) {
      _byOwner.putIfAbsent(toBare, () => []).add(entry);
    }
  }

  @override
  List<ArchivedMessage> query({required String ownerBare, String? withBare}) {
    final all = _byOwner[ownerBare] ?? const <ArchivedMessage>[];
    if (withBare == null) return List.unmodifiable(all);
    return all
        .where((e) => e.fromBare == withBare || e.toBare == withBare)
        .toList(growable: false);
  }

  static Element _clone(Element src) {
    final el = Element(src.name, Map.of(src.attrs));
    for (final c in src.children) {
      if (c is Element) {
        el.appendChild(_clone(c));
      } else if (c is String) {
        el.t(c);
      }
    }
    return el;
  }
}
