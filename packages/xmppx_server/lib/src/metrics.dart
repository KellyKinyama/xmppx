// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

/// Runtime counters maintained by [Server] for the admin /metrics
/// endpoint. Single-isolate, no atomics needed.
class ServerMetrics {
  ServerMetrics();

  /// Stanzas the router refused to deliver (unknown recipient, blocked
  /// sender, rate-limited, malformed, etc.) — every `'drop'` event the
  /// server emits.
  int dropTotal = 0;

  /// Accepted TCP connections refused because a per-IP or global cap
  /// was exceeded — every `'rate-limit'` event the server emits.
  int rateLimitTotal = 0;

  /// Operator log records broadcast via the C96 XEP-0337 event-log
  /// pipeline — every `'log'` event the server emits.
  int logTotal = 0;

  void recordDrop() => dropTotal++;
  void recordRateLimit() => rateLimitTotal++;
  void recordLog() => logTotal++;
}
