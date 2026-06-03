const _escapeMap = <String, String>{
  ' ': r'\20',
  '"': r'\22',
  '&': r'\26',
  "'": r'\27',
  '/': r'\2f',
  ':': r'\3a',
  '<': r'\3c',
  '>': r'\3e',
  '@': r'\40',
};

final _unescapePattern = RegExp(
  r'\\20|\\22|\\26|\\27|\\2f|\\3a|\\3c|\\3e|\\40|\\5c',
);

final _illegalUnescaped = RegExp('[ "&\'/:<>@\\\\]');

/// Detect whether [local] contains characters that need XEP-0106 escaping.
bool detect(String? local) {
  if (local == null || local.isEmpty) return false;
  // strip already-escaped sequences first
  final stripped = local
      .replaceAll(r'\20', '')
      .replaceAll(r'\22', '')
      .replaceAll(r'\26', '')
      .replaceAll(r'\27', '')
      .replaceAll(r'\2f', '')
      .replaceAll(r'\3a', '')
      .replaceAll(r'\3c', '')
      .replaceAll(r'\3e', '')
      .replaceAll(r'\40', '')
      .replaceAll(r'\5c', '');
  return _illegalUnescaped.hasMatch(stripped);
}

/// XEP-0106 escape of a JID localpart.
String escape(String local) {
  // trim surrounding whitespace, then encode backslash first
  var s = local.replaceAll(RegExp(r'^\s+|\s+$'), '');
  s = s.replaceAll(r'\', r'\5c');
  _escapeMap.forEach((k, v) {
    s = s.replaceAll(k, v);
  });
  return s;
}

/// XEP-0106 unescape of a JID localpart.
String unescape(String local) {
  return local.replaceAllMapped(_unescapePattern, (m) {
    switch (m.group(0)) {
      case r'\20':
        return ' ';
      case r'\22':
        return '"';
      case r'\26':
        return '&';
      case r'\27':
        return "'";
      case r'\2f':
        return '/';
      case r'\3a':
        return ':';
      case r'\3c':
        return '<';
      case r'\3e':
        return '>';
      case r'\40':
        return '@';
      case r'\5c':
        return r'\';
    }
    return m.group(0)!;
  });
}
