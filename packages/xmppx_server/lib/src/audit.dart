// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

/// Single record in the security/audit event log.
class AuditEvent {
  AuditEvent({
    required this.timestamp,
    required this.type,
    this.data,
  });

  /// Event time (UTC).
  final DateTime timestamp;

  /// One of the server's named bus events: `session-bound`,
  /// `session-unbound`, `drop`, `log`, `rate-limit`, `auth-throttle`,
  /// `subscribe-throttle`, `accept-rate-limit`, `sasl2-user-agent`,
  /// `shutdown`, `restart`. New types may be added by future XEPs.
  final String type;

  /// Best-effort `toString()` of the event payload (typically a JID,
  /// IP address, or stanza name). May be null when the emit-site
  /// passed null.
  final String? data;

  Map<String, Object?> toJson() => {
        'timestamp': timestamp.toUtc().toIso8601String(),
        'type': type,
        if (data != null) 'data': data,
      };
}

/// Pluggable sink for the audit pipeline. Implementations decide
/// retention (ring buffer, append-only file, syslog, SIEM forwarder…).
abstract class AuditSink {
  void record(AuditEvent event);

  /// Snapshot of recently retained records, newest last. Optional
  /// [type] filters by event name; [limit] caps the result size.
  /// Sinks that do not retain (e.g. fire-and-forget forwarders)
  /// return an empty list.
  List<AuditEvent> recent({String? type, int limit = 100});

  /// Bounded ring-buffer sink that keeps the last [capacity] records
  /// in memory. Default capacity is 1000.
  factory AuditSink.inMemory({int capacity = 1000}) =>
      _RingBufferAuditSink(capacity);
}

class _RingBufferAuditSink implements AuditSink {
  _RingBufferAuditSink(this._capacity);

  final int _capacity;
  final List<AuditEvent> _buf = <AuditEvent>[];

  @override
  void record(AuditEvent event) {
    _buf.add(event);
    if (_buf.length > _capacity) _buf.removeAt(0);
  }

  @override
  List<AuditEvent> recent({String? type, int limit = 100}) {
    Iterable<AuditEvent> view = _buf;
    if (type != null) view = view.where((e) => e.type == type);
    final list = view.toList();
    if (list.length <= limit) return list;
    return list.sublist(list.length - limit);
  }
}
