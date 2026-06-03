import 'dart:convert';

import 'package:crypto/crypto.dart';

/// XEP-0185 dialback key:
///
///   key = HEX(HMAC-SHA-256(SHA-256(secret), "${from} ${to} ${stream_id}"))
///
/// `secret` is the shared dialback secret known to both servers (in a
/// real deployment it lives on disk and is never sent over the wire).
String dialbackKey(
  String secret,
  String from,
  String to,
  String streamId,
) {
  final inner = sha256.convert(utf8.encode(secret)).bytes;
  final mac = Hmac(sha256, inner).convert(
    utf8.encode('$from $to $streamId'),
  );
  return mac.toString();
}
