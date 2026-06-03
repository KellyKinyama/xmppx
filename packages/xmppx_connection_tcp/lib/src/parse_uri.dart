/// Parsed `xmpp://host[:port]` connection URI.
class TcpUri {
  TcpUri({required this.host, this.port});
  final String host;
  final int? port;
}

/// Parse an `xmpp://host[:port]` URI. Returns `null` for non-`xmpp:` schemes
/// (caller should fall through to alternate transports — ws, wss, ...).
TcpUri? parseTcpUri(String service) {
  final u = Uri.parse(service);
  if (u.scheme != 'xmpp' && u.scheme != '') return null;
  final host = u.host.isEmpty ? service : u.host;
  final port = u.hasPort ? u.port : null;
  return TcpUri(host: host, port: port);
}
