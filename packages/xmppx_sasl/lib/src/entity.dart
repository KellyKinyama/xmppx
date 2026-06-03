import 'dart:async';

import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Minimal entity contract SASL needs from its host (typically a
/// `Connection`).
///
/// Defined here rather than in `xmppx_connection` so that this package does
/// not depend on a transport implementation and stays unit-testable with a
/// hand-rolled fake.
abstract class SaslEntity {
  /// Domain the entity is authenticating to (`example.com`).
  String get domain;

  /// Event bus. SASL listens for `'nonza'` to observe `<challenge>`,
  /// `<success>`, `<failure>`.
  Emitter get events;

  /// Send a stanza or nonza out the wire.
  Future<void> send(Element stanza);

  /// Tear down and re-open the stream after `<success>`.
  Future<void> restart();
}
