import 'dart:async';

import 'package:xmppx_connection/xmppx_connection.dart';

/// In-memory full-duplex transport pair. Useful for tests and for
/// piggybacking onto user-supplied byte channels.
class LoopbackTransport implements Transport {
  LoopbackTransport._(this._out, this._in, this._done);

  /// Create a wired pair. Bytes added to `a` arrive on `b.incoming` and
  /// vice versa.
  static (LoopbackTransport, LoopbackTransport) pair() {
    final aOut = StreamController<List<int>>();
    final bOut = StreamController<List<int>>();
    final aDone = Completer<void>();
    final bDone = Completer<void>();
    final a = LoopbackTransport._(aOut, bOut.stream, aDone);
    final b = LoopbackTransport._(bOut, aOut.stream, bDone);
    a._peer = b;
    b._peer = a;
    return (a, b);
  }

  final StreamController<List<int>> _out;
  final Stream<List<int>> _in;
  final Completer<void> _done;
  LoopbackTransport? _peer;
  bool _outClosed = false;

  @override
  Stream<List<int>> get incoming => _in;

  @override
  Future<void> add(List<int> bytes) async {
    if (_outClosed) throw StateError('Output side closed');
    _out.add(bytes);
  }

  @override
  Future<void> endOutput() async {
    if (_outClosed) return;
    _outClosed = true;
    await _out.close();
  }

  @override
  Future<void> close() async {
    await endOutput();
    final peer = _peer;
    if (peer != null && !peer._outClosed) {
      await peer.endOutput();
    }
    if (!_done.isCompleted) _done.complete();
    if (peer != null && !peer._done.isCompleted) peer._done.complete();
  }

  @override
  bool get isSecure => false;

  @override
  Future<void> get done => _done.future;
}
