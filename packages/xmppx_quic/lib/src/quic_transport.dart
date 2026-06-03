// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// `xmppx_connection.Transport` adapter over an `XmppQuicStream`. Lets a
// regular `xmppx_connection.Connection` (and therefore `Client` /
// `Component`) ride on top of XEP-0467 QUIC bidi stream 0.

import 'dart:async';
import 'dart:typed_data';

import 'package:xmppx_connection/xmppx_connection.dart' as conn;

import 'quic_udp_socket.dart';
import 'xmpp_quic_stream.dart';

class QuicTransport implements conn.Transport {
  QuicTransport._(this._stream, {required this.flush, required this.shutdown})
      : _incoming = StreamController<List<int>>() {
    _pump();
  }

  /// Wrap the client side of a freshly-handshaken [XmppQuicClientSocket].
  factory QuicTransport.fromClient(XmppQuicClientSocket sock) {
    return QuicTransport._(
      sock.stream,
      flush: sock.flush,
      shutdown: sock.close,
    );
  }

  /// Wrap the server-side view of an accepted peer.
  factory QuicTransport.fromServerPeer(XmppQuicServerConnection peer) {
    return QuicTransport._(
      peer.stream,
      flush: peer.flush,
      shutdown: () async {},
    );
  }

  final XmppQuicStream _stream;
  final void Function() flush;
  final Future<void> Function() shutdown;
  final StreamController<List<int>> _incoming;
  final Completer<void> _done = Completer<void>();
  Timer? _poll;
  bool _closed = false;

  void _pump() {
    // dart-quiche has no readable-event hook today, so poll the wrapper
    // stream. 5 ms cadence matches the loopback test latency budget.
    _poll = Timer.periodic(const Duration(milliseconds: 5), (_) {
      if (_closed) return;
      while (_stream.isReadable) {
        final (data, fin) = _stream.readBytes();
        if (data.isNotEmpty) _incoming.add(data);
        if (fin) {
          _finish();
          return;
        }
      }
    });
  }

  void _finish() {
    if (_closed) return;
    _closed = true;
    _poll?.cancel();
    if (!_incoming.isClosed) _incoming.close();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  Future<void> add(List<int> bytes) async {
    final buf = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    _stream.writeBytes(buf);
    flush();
  }

  @override
  Future<void> endOutput() async {
    _stream.writeBytes(Uint8List(0), fin: true);
    flush();
  }

  @override
  Future<void> close() async {
    _finish();
    await shutdown();
  }

  /// QUIC always runs over TLS 1.3, so the transport is secure by
  /// construction (XEP-0467 §3.1).
  @override
  bool get isSecure => true;

  @override
  Future<void> get done => _done.future;
}
