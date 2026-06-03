/// Errors raised while parsing XML.
class XmlError implements Exception {
  XmlError(this.message);
  final String message;
  @override
  String toString() => 'XmlError: $message';
}
