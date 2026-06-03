import 'dart:convert';

import 'package:crypto/crypto.dart';

/// XEP-0185 §2 dialback key:
///
///   key = HEX(HMAC-SHA-256(SHA-256(secret), "${receiving} ${originating} ${stream_id}"))
///
/// [receiving] is the domain RECEIVING the `<db:result/>` (i.e. the
/// `to=` of the OS→RS connection), [originating] is the domain that
/// OPENED the originating-server connection (the `from=` of that
/// `<db:result/>`), and [streamId] is the stream id that the receiving
/// server assigned in its `<stream:stream>` response on that conn.
///
/// `secret` is the dialback secret known only to the originating
/// server (XEP-0220 verifies the key on a separate auth connection;
/// the secret never leaves the server).
String dialbackKey(
  String secret, {
  required String receiving,
  required String originating,
  required String streamId,
}) {
  final inner = sha256.convert(utf8.encode(secret)).bytes;
  final mac = Hmac(sha256, inner).convert(
    utf8.encode('$receiving $originating $streamId'),
  );
  return mac.toString();
}
