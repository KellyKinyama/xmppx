import 'dart:async';

import 'emitter.dart';

/// Run a request/response style protocol exchange driven by an [Emitter].
///
/// Mirrors `@xmpp/events`' `procedure(entity, stanza, handler)`:
///
/// * If [stanza] is non-null, send it via [send] (errors reject the
///   procedure).
/// * Subscribe to the [event] (default `'nonza'`) on [emitter]. For every
///   incoming payload, run [handler]. The handler may resolve the procedure
///   by calling its `done` callback (optionally with a result value), or
///   throw to reject it.
///
/// The listener is removed on resolve, reject, or handler throw.
Future<T> procedure<T>({
  required Emitter emitter,
  required FutureOr<void> Function(
    Object element,
    void Function([T? result]) done,
  )
  handler,
  Object? sendStanza,
  Future<void> Function(Object)? send,
  String event = 'nonza',
}) {
  final c = Completer<T>();
  late final void Function(dynamic, [dynamic]) listener;

  void reject(Object err, [StackTrace? st]) {
    emitter.off(event, listener);
    if (!c.isCompleted) c.completeError(err, st);
  }

  void done([T? result]) {
    emitter.off(event, listener);
    if (!c.isCompleted) c.complete(result);
  }

  listener = (a, [b]) async {
    try {
      await handler(a as Object, done);
    } catch (e, st) {
      reject(e, st);
    }
  };
  emitter.on(event, listener);

  if (sendStanza != null) {
    if (send == null) {
      reject(ArgumentError('procedure: sendStanza given without send'));
    } else {
      Future<void>(() => send(sendStanza)).catchError((Object e, StackTrace s) {
        reject(e, s);
      });
    }
  }

  return c.future;
}
