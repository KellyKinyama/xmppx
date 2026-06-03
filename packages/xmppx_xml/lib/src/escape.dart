/// XML attribute / text escaping.
///
/// Mirrors what `ltx` does when serialising an Element.
String escapeXml(String s) {
  final out = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    switch (c) {
      case 0x26: // &
        out.write('&amp;');
      case 0x3C: // <
        out.write('&lt;');
      case 0x3E: // >
        out.write('&gt;');
      default:
        out.writeCharCode(c);
    }
  }
  return out.toString();
}

String escapeAttr(String s) {
  final out = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    switch (c) {
      case 0x26:
        out.write('&amp;');
      case 0x3C:
        out.write('&lt;');
      case 0x3E:
        out.write('&gt;');
      case 0x22: // "
        out.write('&quot;');
      case 0x0A: // \n
        out.write('&#xA;');
      case 0x0D: // \r
        out.write('&#xD;');
      case 0x09: // \t
        out.write('&#x9;');
      default:
        out.writeCharCode(c);
    }
  }
  return out.toString();
}

/// Resolve a numeric or named XML entity reference body (without the leading
/// `&` and trailing `;`). Returns null if not recognised.
String? resolveEntity(String body) {
  if (body.isEmpty) return null;
  if (body.codeUnitAt(0) == 0x23) {
    // numeric
    if (body.length > 1 &&
        (body.codeUnitAt(1) == 0x78 || body.codeUnitAt(1) == 0x58)) {
      final n = int.tryParse(body.substring(2), radix: 16);
      if (n == null) return null;
      return String.fromCharCode(n);
    }
    final n = int.tryParse(body.substring(1));
    if (n == null) return null;
    return String.fromCharCode(n);
  }
  switch (body) {
    case 'amp':
      return '&';
    case 'lt':
      return '<';
    case 'gt':
      return '>';
    case 'quot':
      return '"';
    case 'apos':
      return "'";
  }
  return null;
}
