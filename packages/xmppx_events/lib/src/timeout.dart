/// Raised when a Future does not complete within an allowed window.
class TimeoutErr implements Exception {
  TimeoutErr([this.message = 'Timeout']);
  final String message;
  @override
  String toString() => 'TimeoutErr: $message';
}

/// Race [future] against [ms]; throw [TimeoutErr] if it loses.
Future<T> withTimeout<T>(Future<T> future, Duration timeout) {
  return future.timeout(timeout, onTimeout: () => throw TimeoutErr());
}
