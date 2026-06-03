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
