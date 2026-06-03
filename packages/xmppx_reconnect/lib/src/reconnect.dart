import 'dart:async';

import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_events/xmppx_events.dart';

/// Supervisor that keeps a [Client] connected by re-running a user-supplied
/// `connect` callback whenever the underlying transport drops.
///
/// Port of `@xmpp/reconnect`. The JS version owns a single XMPP entity and
/// swaps its transport; in Dart the [Client]'s [Connection] is final, so we
/// produce a fresh [Client] each cycle and hand it back via [current] /
/// `'reconnected'` events.
///
/// Events on [events]:
/// - `reconnecting` — payload: int attempt number (0-based) — fires after a
///   disconnect, before the connect callback runs.
/// - `reconnected`  — payload: [Client] — fires after a successful reconnect.
/// - `error`        — payload: [Object] — connect attempt failed (will retry
///   unless `maxAttempts` reached).
/// - `failed`       — payload: [Object] — gave up after `maxAttempts`.
class Reconnect {
  Reconnect({
    required Future<Client> Function() connect,
    Duration delay = const Duration(seconds: 1),
    int? maxAttempts,
  }) : _connect = connect,
       _delay = delay,
       _maxAttempts = maxAttempts;

  final Future<Client> Function() _connect;
  final Duration _delay;
  final int? _maxAttempts;
  final Emitter events = Emitter();

  Client? _current;
  Timer? _timer;
  int _attempts = 0;
  bool _stopped = false;
  void Function(Object?, [Object?])? _disconnectListener;

  /// Most recently connected client, or `null` before [start] / during a
  /// reconnect window.
  Client? get current => _current;

  /// Number of reconnect attempts since the last successful connection.
  /// Reset to 0 after each `reconnected` event.
  int get attempts => _attempts;

  /// Run the connect callback once, wire up the disconnect watcher, and
  /// return the initial [Client]. Errors propagate to the caller (the very
  /// first connect is the user's problem — there's nothing to recover yet).
  Future<Client> start() async {
    if (_stopped) {
      throw StateError('Reconnect.start() called after stop()');
    }
    final c = await _connect();
    _adopt(c);
    return c;
  }

  /// Tear down: stop watching for disconnects and cancel any pending
  /// reconnect timer. Idempotent. Does NOT close the current [Client] —
  /// the caller owns its lifecycle.
  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    _detach();
  }

  void _adopt(Client c) {
    _current = c;
    _attempts = 0;
    void onDisc(Object? _, [Object? __]) => _scheduleReconnect();
    _disconnectListener = onDisc;
    c.connection.events.on('disconnected', onDisc);
  }

  void _detach() {
    final c = _current;
    final l = _disconnectListener;
    if (c != null && l != null) {
      c.connection.events.off('disconnected', l);
    }
    _disconnectListener = null;
  }

  void _scheduleReconnect() {
    if (_stopped) return;
    if (_timer != null) return; // already pending
    _detach();
    _current = null;
    _timer = Timer(_delay, _tryReconnect);
  }

  Future<void> _tryReconnect() async {
    _timer = null;
    if (_stopped) return;
    _attempts += 1;
    events.emit('reconnecting', _attempts);
    try {
      final c = await _connect();
      if (_stopped) return;
      _adopt(c);
      events.emit('reconnected', c);
    } catch (e) {
      if (_stopped) return;
      events.emit('error', e);
      if (_maxAttempts != null && _attempts >= _maxAttempts) {
        events.emit('failed', e);
        return;
      }
      _timer = Timer(_delay, _tryReconnect);
    }
  }
}
