import 'package:xmppx_jid/xmppx_jid.dart';

/// A parsed XEP-0147 `xmpp:` URI.
class XmppUri {
  XmppUri({required this.path, this.authority, this.query});

  /// The acting account, if the URI used the `xmpp://AUTH/PATH?...` form.
  final JID? authority;

  /// The target JID.
  final JID path;

  /// The action + parameters, if the URI carried a query component.
  final XmppUriQuery? query;

  @override
  String toString() => 'XmppUri(authority=$authority, path=$path, query=$query)';
}

/// Action + parameters carried in the query component (after `?`).
///
/// Example: `?message;subject=Hi%20there;body=hello` →
/// `XmppUriQuery(type:'message', params:{'subject':'Hi there','body':'hello'})`.
class XmppUriQuery {
  XmppUriQuery({required this.type, required this.params});

  /// The action keyword (`message`, `join`, `subscribe`, ...).
  final String type;

  /// Decoded `name=value` pairs separated by `;` after the action.
  /// Names and values are percent-decoded.
  final Map<String, String> params;

  @override
  String toString() => 'XmppUriQuery(type=$type, params=$params)';
}

/// Parses an `xmpp:` URI per XEP-0147.
///
/// Throws [FormatException] if the input doesn't start with `xmpp:` or
/// the JID portion is invalid.
XmppUri parseXmppUri(String input) {
  if (!input.startsWith('xmpp:')) {
    throw FormatException('not an xmpp URI', input);
  }
  var rest = input.substring(5);

  JID? authority;
  if (rest.startsWith('//')) {
    rest = rest.substring(2);
    final slash = rest.indexOf('/');
    if (slash < 0) {
      throw FormatException('xmpp:// requires a path', input);
    }
    authority = parseJid(Uri.decodeComponent(rest.substring(0, slash)));
    rest = rest.substring(slash + 1);
  }

  final qIdx = rest.indexOf('?');
  final pathPart = qIdx < 0 ? rest : rest.substring(0, qIdx);
  final queryPart = qIdx < 0 ? null : rest.substring(qIdx + 1);

  // JID is allowed to be empty resource (`alice@example.com/`); preserve
  // the trailing `/` like the JS reference does.
  final path = parseJid(Uri.decodeComponent(pathPart));

  XmppUriQuery? q;
  if (queryPart != null) {
    final parts = queryPart.split(';');
    final type = parts.first;
    final params = <String, String>{};
    for (final pair in parts.skip(1)) {
      if (pair.isEmpty) continue;
      final eq = pair.indexOf('=');
      if (eq < 0) {
        params[Uri.decodeQueryComponent(pair)] = '';
      } else {
        params[Uri.decodeQueryComponent(pair.substring(0, eq))] =
            Uri.decodeQueryComponent(pair.substring(eq + 1));
      }
    }
    q = XmppUriQuery(type: type, params: params);
  }

  return XmppUri(authority: authority, path: path, query: q);
}
