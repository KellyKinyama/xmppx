import 'dart:async';
import 'dart:io';

import 'package:xmppx_connection/xmppx_connection.dart';

/// [Transport] implementation backed by a `dart:io` [Socket].
///
/// Plain (non-TLS) TCP; can be upgraded to TLS in-place via
/// [upgradeServer] / [upgradeClient] (XMPP STARTTLS, RFC 6120 §5).
class TcpTransport implements Transport {
  TcpTransport._(Socket socket) : _socket = socket {
    _incoming = StreamController<List<int>>();
    _attachSocket();
  }

  /// Connect to `host:port`.
  static Future<TcpTransport> connect(
    String host,
    int port, {
    Duration? timeout,
  }) async {
    final s = await Socket.connect(host, port, timeout: timeout);
    s.setOption(SocketOption.tcpNoDelay, true);
    return TcpTransport._(s);
  }

  /// Wrap an already-accepted [Socket] (server side).
  factory TcpTransport.fromSocket(Socket socket) => TcpTransport._(socket);

  Socket _socket;
  StreamSubscription<List<int>>? _sub;
  late final StreamController<List<int>> _incoming;
  final Completer<void> _done = Completer<void>();
  bool _isSecure = false;
  bool _isUpgrading = false;

  void _attachSocket() {
    _sub = _socket.listen(
      _incoming.add,
      onError: (Object e, StackTrace st) => _incoming.addError(e, st),
      onDone: () {
        // During an upgrade the underlying socket subscription is
        // cancelled and replaced; suppress the done-propagation in that
        // window so the consumer's stream stays open.
        if (!_isUpgrading && !_done.isCompleted) {
          _done.complete();
          unawaited(_incoming.close());
        }
      },
      cancelOnError: false,
    );
  }

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  bool get isSecure => _isSecure;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> add(List<int> bytes) async => _socket.add(bytes);

  @override
  Future<void> endOutput() async {
    await _socket.flush();
    await _socket.close();
  }

  @override
  Future<void> close() async {
    try {
      _socket.destroy();
    } finally {
      if (!_done.isCompleted) _done.complete();
      if (!_incoming.isClosed) await _incoming.close();
    }
  }

  /// Upgrade this transport to a server-side TLS session.
  Future<void> upgradeServer(SecurityContext context) async {
    _isUpgrading = true;
    try {
      final old = _sub;
      _sub = null;
      old?.pause();
      final secure = await SecureSocket.secureServer(_socket, context);
      _socket = secure;
      _isSecure = true;
      _attachSocket();
    } finally {
      _isUpgrading = false;
    }
  }

  /// Upgrade this transport to a client-side TLS session.
  Future<void> upgradeClient({
    String? host,
    bool Function(X509Certificate)? onBadCertificate,
  }) async {
    _isUpgrading = true;
    try {
      final old = _sub;
      _sub = null;
      old?.pause();
      final secure = await SecureSocket.secure(
        _socket,
        host: host,
        onBadCertificate: onBadCertificate,
      );
      _socket = secure;
      _isSecure = true;
      _attachSocket();
    } finally {
      _isUpgrading = false;
    }
  }
}
