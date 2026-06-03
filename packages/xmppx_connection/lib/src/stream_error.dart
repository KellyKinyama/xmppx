import 'package:xmppx_xml/xmppx_xml.dart';

const String streamsNs = 'urn:ietf:params:xml:ns:xmpp-streams';

/// RFC 6120 §4.9 stream error.
class StreamError implements Exception {
  StreamError(this.condition, {this.text, this.element});

  final String condition;
  final String? text;
  final Element? element;

  static StreamError fromElement(Element element) {
    final kids = element.childElements.toList();
    if (kids.isEmpty)
      return StreamError('undefined-condition', element: element);
    final condition = kids[0].name;
    String? text;
    for (final c in kids.skip(1)) {
      if (c.name == 'text') {
        text = c.text;
        break;
      }
    }
    return StreamError(condition, text: text, element: element);
  }

  @override
  String toString() =>
      'StreamError: $condition${text != null && text!.isNotEmpty ? ' - $text' : ''}';

  /// RFC 6120 §4.9.3.16: when [condition] is `see-other-host`, the
  /// condition element's text carries an authority — either `host`,
  /// `host:port`, `[ipv6]`, or `[ipv6]:port`. Returns null when this is
  /// not a see-other-host error or the payload is unparseable. Default
  /// port is the XMPP c2s default 5222.
  ({String host, int port})? get seeOtherHost {
    if (condition != 'see-other-host') return null;
    final el = element;
    if (el == null) return null;
    String? raw;
    for (final c in el.childElements) {
      if (c.name == 'see-other-host' || c.localName == 'see-other-host') {
        raw = c.text.trim();
        break;
      }
    }
    if (raw == null || raw.isEmpty) return null;
    if (raw.startsWith('[')) {
      final close = raw.indexOf(']');
      if (close < 0) return null;
      final host = raw.substring(1, close);
      if (close == raw.length - 1) return (host: host, port: 5222);
      if (raw[close + 1] != ':') return null;
      final port = int.tryParse(raw.substring(close + 2));
      if (port == null) return null;
      return (host: host, port: port);
    }
    final colon = raw.lastIndexOf(':');
    if (colon < 0) return (host: raw, port: 5222);
    final port = int.tryParse(raw.substring(colon + 1));
    if (port == null) return null;
    return (host: raw.substring(0, colon), port: port);
  }
}
