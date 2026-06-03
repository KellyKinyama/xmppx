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
}
