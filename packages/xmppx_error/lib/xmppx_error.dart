library;

import 'package:xmppx_xml/xmppx_xml.dart';

/// XMPP defined-condition error. See RFC 6120 §4.9.2 (stream errors) and
/// §8.3 (stanza errors); both share a `<condition/> + <text/> +
/// <application/>` shape.
class XmppError implements Exception {
  XmppError(this.condition, {this.text, this.application, this.element});

  final String condition;
  final String? text;
  final Element? application;
  final Element? element;

  @override
  String toString() =>
      'XmppError: $condition${text != null && text!.isNotEmpty ? ' - $text' : ''}';

  /// Reconstruct from a `<error>...<condition/><text/><app/></error>` element
  /// (stanza error) or `<stream:error>...</stream:error>` (stream error).
  static XmppError fromElement(Element element) {
    final kids = element.childElements.toList();
    if (kids.isEmpty) {
      return XmppError('undefined-condition', element: element);
    }
    final condition = kids[0].name;
    String? text;
    Element? app;
    if (kids.length > 1) {
      if (kids[1].name == 'text') {
        text = kids[1].text;
      } else {
        app = kids[1];
      }
      if (kids.length > 2) app = kids[2];
    }
    return XmppError(condition, text: text, application: app, element: element);
  }
}

/// RFC 6120 §8.3 stanza error — adds `type` (cancel / auth / modify / wait /
/// continue) on top of [XmppError].
class StanzaError extends XmppError {
  StanzaError(
    super.condition, {
    this.type,
    super.text,
    super.application,
    super.element,
  });

  final String? type;

  static StanzaError fromStanzaError(Element error) {
    final base = XmppError.fromElement(error);
    return StanzaError(
      base.condition,
      type: error.attrs['type'],
      text: base.text,
      application: base.application,
      element: error,
    );
  }

  @override
  String toString() =>
      'StanzaError(${type ?? '?'}): $condition${text != null && text!.isNotEmpty ? ' - $text' : ''}';
}

/// RFC 6120 §8.3.2 stanza-error namespace.
const String nsStanzasError = 'urn:ietf:params:xml:ns:xmpp-stanzas';

/// RFC 6120 §4.9.3 stream-error namespace.
const String nsStreamsError = 'urn:ietf:params:xml:ns:xmpp-streams';

/// Build a `<stream:error>` element with [condition] (RFC 6120 §4.9.3),
/// optionally with `<text xml:lang='en'>` and an application-specific
/// child.
Element streamErrorElement(
  String condition, {
  String? text,
  Element? application,
}) {
  final err = Element('stream:error');
  err.c(condition, {'xmlns': nsStreamsError});
  if (text != null && text.isNotEmpty) {
    err.c('text', {'xmlns': nsStreamsError, 'xml:lang': 'en'}).t(text);
  }
  if (application != null) err.appendChild(application);
  return err;
}

/// Build the stanza-error reply (RFC 6120 §8.3) for [original]. Swaps
/// `from`/`to`, sets `type='error'`, attaches `<error type=...>` with
/// [condition] in the xmpp-stanzas namespace plus optional `<text/>`
/// and application-specific child.
///
/// [type] is one of `auth`, `cancel`, `continue`, `modify`, `wait`.
/// [from] overrides the reply `from` (defaults to original `to` or
/// empty); useful when the server speaks on behalf of a domain or
/// non-existent JID.
Element stanzaErrorReply(
  Element original,
  String condition,
  String type, {
  String? text,
  Element? application,
  String? from,
}) {
  final reply = Element(original.name, {
    'type': 'error',
    if (original.attrs['id'] != null) 'id': original.attrs['id']!,
    'from': from ?? original.attrs['to'] ?? '',
    if (original.attrs['from'] != null) 'to': original.attrs['from']!,
  });
  final err = reply.c('error', {'type': type});
  err.c(condition, {'xmlns': nsStanzasError});
  if (text != null && text.isNotEmpty) {
    err.c('text', {'xmlns': nsStanzasError, 'xml:lang': 'en'}).t(text);
  }
  if (application != null) err.appendChild(application);
  return reply;
}
