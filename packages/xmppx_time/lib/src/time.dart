String xmppDateTime([DateTime? d]) {
  final t = (d ?? DateTime.now()).toUtc().toIso8601String();
  final dot = t.indexOf('.');
  return (dot < 0 ? t.substring(0, t.length - 1) : t.substring(0, dot)) + 'Z';
}

String xmppDate([DateTime? d]) => xmppDateTime(d).split('T').first;

String xmppTime([DateTime? d]) => xmppDateTime(d).split('T')[1];

String xmppOffset([DateTime? d]) {
  final off = (d ?? DateTime.now()).timeZoneOffset;
  final sign = off.isNegative ? '-' : '+';
  final mins = off.inMinutes.abs();
  String pad(int v) => v < 10 ? '0$v' : '$v';
  return '$sign${pad(mins ~/ 60)}:${pad(mins % 60)}';
}
