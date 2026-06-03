// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Single-bidi-stream wrapper that carries an XMPP stream over QUIC
// per XEP-0467 §3. C39a scaffold: no real socket; callers must
// shuttle packets manually via `Connection.send` / `recv`. Acts on
// raw bytes — XML framing is the caller's responsibility for now.

import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart';

/// A single QUIC bidi stream carrying an XMPP `<stream:stream>`.
///
/// XEP-0467 §3.2: the entire XMPP stream is multiplexed onto one
/// bidi stream (id 0 for client-initiated, 1 for the server's reply
/// half). For C39a we expose [streamId] explicitly; C39b will hide it.
class XmppQuicStream {
  XmppQuicStream({
    required this.conn,
    required this.streamId,
  });

  final Connection conn;
  final int streamId;

  /// Stage [bytes] for transmission on this stream. Caller must then
  /// pull and ship application-epoch packets via [Connection.send].
  ///
  /// Returns the number of bytes actually accepted into the stream's
  /// send buffer (may be less than [bytes].length if flow control is
  /// tight).
  int writeBytes(List<int> bytes, {bool fin = false}) {
    final buf =
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    return conn.streamSend(streamId, buf, fin: fin);
  }

  /// True if there are buffered bytes the application has not yet
  /// drained via [readBytes].
  bool get isReadable => conn.streamReadable(streamId);

  /// Drain everything currently readable, up to [max] bytes. Returns
  /// `(bytes, fin)` where `fin` is true if this drain reached the
  /// peer's FIN. Returns `(empty, false)` if nothing is readable.
  (Uint8List bytes, bool fin) readBytes({int max = 16 * 1024}) {
    if (!isReadable) {
      return (Uint8List(0), false);
    }
    final out = Uint8List(max);
    final (n, fin) = conn.streamRecv(streamId, out);
    return (Uint8List.sublistView(out, 0, n), fin);
  }
}
