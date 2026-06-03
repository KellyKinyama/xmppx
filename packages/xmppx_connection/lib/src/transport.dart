import 'dart:async';

/// Bytes-in/bytes-out abstraction so [Connection] is testable without a
/// real socket. Implementations: `TcpTransport`, `WebSocketTransport`,
/// `LoopbackTransport` (in tests).
abstract class Transport {
  /// Incoming bytes from the peer.
  Stream<List<int>> get incoming;

  /// Send raw bytes to the peer. Returns when the bytes are queued.
  Future<void> add(List<int> bytes);

  /// Half-close the outbound side (we won't write more). The peer should
  /// then close their side and our [incoming] stream will end.
  Future<void> endOutput();

  /// Force-close in both directions.
  Future<void> close();

  /// True if the underlying socket is TLS-secured. Defaults to `false`.
  bool get isSecure => false;

  /// Resolves when the transport is fully closed (read + write).
  Future<void> get done;
}
