import 'package:xmppx_xml/xmppx_xml.dart';

/// Pluggable hook through which a [Server] can hand stanzas off to a
/// peer node in a multi-node cluster.
///
/// xmppx_server consults this when a stanza is addressed to a bare JID
/// that has no local sessions. If [hasRemoteBinding] returns true,
/// [deliver] is invoked instead of falling back to offline storage.
/// Cluster transports also typically subscribe to the `session-bound`
/// and `session-unbound` events on [Server.events] to keep the
/// remote-binding map up to date.
abstract class RemoteRouter {
  /// True iff some peer node has reported an active session whose bare
  /// JID equals [bareJid].
  bool hasRemoteBinding(String bareJid);

  /// Hand [stanza] (already attributed with `from`) to a peer node for
  /// delivery. Returns true when accepted; false (or a rejected future)
  /// means the caller should fall back to offline storage.
  Future<bool> deliver(Element stanza);
}
