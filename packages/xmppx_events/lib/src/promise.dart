import 'dart:async';

import 'emitter.dart';
import 'timeout.dart';

/// Wait for [target] to emit [event] (or [rejectEvent], which becomes a
/// thrown error). Optional [timeout] bounds the wait. Mirrors
/// `@xmpp/events`'s `promise(emitter, event)` helper.
Future<Object?> waitForEvent(
  Emitter target,
  String event, {
  String? rejectEvent = 'error',
  Duration? timeout,
}) {
  final completer = Completer<Object?>();

  void onEvent(Object? a, [Object? b, Object? c]) {
    if (completer.isCompleted) return;
    completer.complete(a);
  }

  void onError(Object? a, [Object? b, Object? c]) {
    if (completer.isCompleted) return;
    completer.completeError(a ?? StateError('Unknown error'));
  }

  target.on(event, onEvent);
  if (rejectEvent != null) target.on(rejectEvent, onError);

  final f = completer.future.whenComplete(() {
    target.off(event, onEvent);
    if (rejectEvent != null) target.off(rejectEvent, onError);
  });

  if (timeout != null) {
    // Drive the timeout through the completer so the whenComplete
    // cleanup ALWAYS runs — withTimeout on a fresh outer future would
    // leave the inner listeners dangling forever.
    Timer(timeout, () {
      if (!completer.isCompleted) completer.completeError(TimeoutErr());
    });
  }
  return f;
}
