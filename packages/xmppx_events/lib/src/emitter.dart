/// Minimal Node-style EventEmitter on top of plain callbacks.
///
/// We don't use Dart's broadcast Streams here because xmpp.js relies on
/// `error` semantics (emit('error', e) with no listener throws) and on the
/// ability to register a listener for *any* event name from within another
/// listener's callback synchronously. Streams give us neither cleanly.
class Emitter {
  final Map<String, List<Function>> _listeners = {};
  final Map<String, List<Function>> _onceWrappers = {};

  void on(String event, Function handler) {
    (_listeners[event] ??= <Function>[]).add(handler);
  }

  void once(String event, Function handler) {
    void wrapper([Object? a, Object? b, Object? c]) {
      off(event, wrapper);
      _invoke(handler, a, b, c);
    }

    (_onceWrappers[event] ??= <Function>[]).add(handler);
    (_listeners[event] ??= <Function>[]).add(wrapper);
  }

  void off(String event, Function handler) {
    final list = _listeners[event];
    if (list == null) return;
    list.remove(handler);
    if (list.isEmpty) _listeners.remove(event);
  }

  void removeAllListeners([String? event]) {
    if (event == null) {
      _listeners.clear();
      _onceWrappers.clear();
    } else {
      _listeners.remove(event);
      _onceWrappers.remove(event);
    }
  }

  int listenerCount(String event) => _listeners[event]?.length ?? 0;

  /// Emit. Returns `true` if at least one listener was invoked. Emitting an
  /// `error` event with no listeners throws the argument (Node parity).
  bool emit(String event, [Object? a, Object? b, Object? c]) {
    final list = _listeners[event];
    if (list == null || list.isEmpty) {
      if (event == 'error') {
        throw a ?? StateError('Unhandled "error" event');
      }
      return false;
    }
    // copy so listeners may mutate the registration during dispatch
    for (final h in List<Function>.of(list)) {
      _invoke(h, a, b, c);
    }
    return true;
  }

  static void _invoke(Function h, Object? a, Object? b, Object? c) {
    // Dispatch dynamically so handlers with required, optional, or named
    // positional parameters all work. Try most-arguments first; fall back on
    // arity errors. NoSuchMethodError is the canonical signal here.
    try {
      (h as dynamic)(a, b, c);
      return;
    } on NoSuchMethodError {
      // try fewer args
    } on TypeError {
      // type mismatch — fall through to a wider try
    }
    try {
      (h as dynamic)(a, b);
      return;
    } on NoSuchMethodError {
    } on TypeError {}
    try {
      (h as dynamic)(a);
      return;
    } on NoSuchMethodError {
    } on TypeError {}
    (h as dynamic)();
  }
}
