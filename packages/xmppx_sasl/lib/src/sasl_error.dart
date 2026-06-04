import 'package:xmppx_xml/xmppx_xml.dart';

/// SASL namespace, RFC 6120 §6.
const String nsSasl = 'urn:ietf:params:xml:ns:xmpp-sasl';

/// Defined SASL `<failure>` conditions (RFC 6120 §6.5).
const Set<String> saslConditions = {
  'aborted',
  'account-disabled',
  'credentials-expired',
  'encryption-required',
  'incorrect-encoding',
  'invalid-authzid',
  'invalid-mechanism',
  'malformed-request',
  'mechanism-too-weak',
  'not-authorized',
  'temporary-auth-failure',
};

/// Error raised when SASL negotiation fails — either structurally (no
/// compatible mechanism) or because the server returned `<failure>`.
class SaslError implements Exception {
  SaslError(
    this.message, {
    this.condition,
    this.text,
    this.application,
    this.element,
  });

  /// Parse a `<failure xmlns='urn:ietf:params:xml:ns:xmpp-sasl'>...` (or the
  /// SASL2 namespace `urn:xmpp:sasl:2` — defined conditions are matched by
  /// local name as in @xmpp/sasl/lib/SASLError.js).
  factory SaslError.fromElement(Element el) {
    String? cond;
    String? text;
    Element? app;
    for (final c in el.children) {
      if (c is! Element) continue;
      if (c.name == 'text') {
        text = c.text;
      } else if (saslConditions.contains(c.name)) {
        cond = c.name;
      } else {
        app ??= c;
      }
    }
    return SaslError(
      cond ?? 'sasl-failure',
      condition: cond,
      text: text,
      application: app,
      element: el,
    );
  }

  final String message;
  final String? condition;
  final String? text;
  final Element? application;
  final Element? element;

  @override
  String toString() {
    final t = text == null ? '' : ' — $text';
    return 'SaslError($message)$t';
  }
}
