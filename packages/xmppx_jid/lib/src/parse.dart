import 'jid.dart';

/// Parse a string `local@domain/resource` into a [JID].
///
/// Mirrors xmpp.js semantics: the localpart and resource are optional, the
/// domain is required.
JID parseJid(String s) {
  String? local;
  String? resource;
  var rest = s;
  final slash = rest.indexOf('/');
  if (slash >= 0) {
    resource = rest.substring(slash + 1);
    rest = rest.substring(0, slash);
  }
  final at = rest.indexOf('@');
  if (at >= 0) {
    local = rest.substring(0, at);
    rest = rest.substring(at + 1);
  }
  return JID(local, rest, resource);
}
