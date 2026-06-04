import 'package:test/test.dart';
import 'package:xmppx_events/xmppx_events.dart';

void main() {
  group('Emitter', () {
    test('on/emit/off', () {
      final e = Emitter();
      final got = <Object?>[];
      void h(Object? v) => got.add(v);
      e.on('x', h);
      e.emit('x', 1);
      e.emit('x', 2);
      e.off('x', h);
      e.emit('x', 3);
      expect(got, [1, 2]);
    });

    test('once fires exactly once', () {
      final e = Emitter();
      var n = 0;
      e.once('x', () => n++);
      e.emit('x');
      e.emit('x');
      expect(n, 1);
    });

    test('emit error with no listener throws', () {
      final e = Emitter();
      expect(() => e.emit('error', Exception('boom')), throwsException);
    });

    test('listener may register another during dispatch', () {
      final e = Emitter();
      var late = 0;
      e.on('x', () {
        e.on('x', () => late++);
      });
      e.emit('x');
      expect(late, 0);
      e.emit('x');
      expect(late, 1);
    });
  });

  group('waitForEvent', () {
    test('resolves with payload', () async {
      final e = Emitter();
      Future.microtask(() => e.emit('hi', 42));
      final v = await waitForEvent(e, 'hi');
      expect(v, 42);
    });

    test('rejects on error event', () async {
      final e = Emitter();
      Future.microtask(() => e.emit('error', Exception('nope')));
      await expectLater(waitForEvent(e, 'hi'), throwsException);
    });

    test('honours timeout', () async {
      final e = Emitter();
      await expectLater(
        waitForEvent(
          e,
          'never',
          rejectEvent: null,
          timeout: const Duration(milliseconds: 20),
        ),
        throwsA(isA<TimeoutErr>()),
      );
    });

    // Ported from @xmpp/events/test/promise.test.js — `promise(emitter,
    // event, errorEvent)` must register a listener for both events and
    // tear BOTH down whether it resolves or rejects.
    test('registers listeners for both event and rejectEvent', () async {
      final e = Emitter();
      expect(e.listenerCount('connect'), 0);
      expect(e.listenerCount('error'), 0);
      final p = waitForEvent(e, 'connect', rejectEvent: 'error');
      expect(e.listenerCount('connect'), 1);
      expect(e.listenerCount('error'), 1);
      Future.microtask(() => e.emit('connect', 'payload'));
      expect(await p, 'payload');
      expect(e.listenerCount('connect'), 0);
      expect(e.listenerCount('error'), 0);
    });

    test('removes BOTH listeners after a rejection too', () async {
      final e = Emitter();
      final p = waitForEvent(e, 'connect', rejectEvent: 'error');
      expect(e.listenerCount('connect'), 1);
      expect(e.listenerCount('error'), 1);
      Future.microtask(() => e.emit('error', Exception('boom')));
      await expectLater(p, throwsException);
      expect(e.listenerCount('connect'), 0);
      expect(e.listenerCount('error'), 0);
    });

    test('removes BOTH listeners after a timeout', () async {
      final e = Emitter();
      final p = waitForEvent(
        e,
        'never',
        rejectEvent: 'error',
        timeout: const Duration(milliseconds: 20),
      );
      expect(e.listenerCount('never'), 1);
      expect(e.listenerCount('error'), 1);
      await expectLater(p, throwsA(isA<TimeoutErr>()));
      expect(e.listenerCount('never'), 0);
      expect(e.listenerCount('error'), 0);
    });
  });

  group('procedure', () {
    test('sends first stanza, resolves when handler calls done()', () async {
      final e = Emitter();
      final sent = <Object>[];
      final f = procedure<String>(
        emitter: e,
        sendStanza: 'ping',
        send: (s) async => sent.add(s),
        handler: (el, done) {
          if (el == 'pong') done('ok');
        },
      );
      // microtask for the send to land
      await Future<void>.delayed(Duration.zero);
      expect(sent, ['ping']);
      e.emit('nonza', 'noise');
      e.emit('nonza', 'pong');
      expect(await f, 'ok');
      // listener removed
      expect(e.listenerCount('nonza'), 0);
    });

    test('handler throw rejects the procedure and removes listener', () async {
      final e = Emitter();
      final f = procedure<void>(
        emitter: e,
        handler: (el, done) => throw StateError('boom'),
      );
      e.emit('nonza', 'x');
      await expectLater(f, throwsA(isA<StateError>()));
      expect(e.listenerCount('nonza'), 0);
    });

    test('send failure rejects the procedure', () async {
      final e = Emitter();
      final f = procedure<void>(
        emitter: e,
        sendStanza: 'go',
        send: (_) async => throw StateError('offline'),
        handler: (_, __) {},
      );
      await expectLater(f, throwsA(isA<StateError>()));
      expect(e.listenerCount('nonza'), 0);
    });
  });
}
