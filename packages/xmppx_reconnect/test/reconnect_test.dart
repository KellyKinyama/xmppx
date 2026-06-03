@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_reconnect/xmppx_reconnect.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('Reconnect (C29)', () {
    test('rebuilds the client after a transport drop', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);
      final port = server.port;

      final reconnect = Reconnect(
        delay: const Duration(milliseconds: 50),
        connect: () async {
          final c = await Client.tcp(host: '127.0.0.1', port: port);
          await c.start(
            jid: parseJid('alice@example.com'),
            password: 'p',
          );
          return c;
        },
      );
      addTearDown(reconnect.stop);

      final first = await reconnect.start();
      expect(first, isNotNull);

      Client? reconnected;
      reconnect.events.on('reconnected', (Object? c, [Object? _]) {
        reconnected ??= c as Client;
      });

      // Force-drop the underlying transport.
      await first.connection.disconnect();

      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (DateTime.now().isBefore(deadline) && reconnected == null) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      expect(reconnected, isNotNull,
          reason: 'a fresh Client should be produced after disconnect');
      expect(identical(reconnected, first), isFalse);
      expect(reconnect.current, same(reconnected));
      expect(reconnect.attempts, 0,
          reason: 'attempts counter resets after a successful reconnect');
    });

    test('gives up after maxAttempts and emits "failed"', () async {
      // Pick a free port then immediately abandon it — connect() will fail
      // on every attempt.
      final probe = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({}),
      );
      await probe.listen(host: '127.0.0.1', port: 0);
      final deadPort = probe.port;
      await probe.close();

      final reconnect = Reconnect(
        delay: const Duration(milliseconds: 30),
        maxAttempts: 2,
        connect: () async {
          final c = await Client.tcp(host: '127.0.0.1', port: deadPort);
          await c.start(
            jid: parseJid('alice@example.com'),
            password: 'p',
          );
          return c;
        },
      );
      addTearDown(reconnect.stop);

      // Initial start fails — caller's problem per the API, so swallow it.
      await expectLater(reconnect.start(), throwsA(anything));

      // Manually arm the supervisor as if a previous connect had succeeded:
      // emit a fake disconnect by directly scheduling. Simpler — just retry
      // by listening for 'failed'. To kick off retries we exploit the fact
      // that errors thrown from the initial start() leave the supervisor
      // un-armed; emit the failure path by invoking via a stub.
      //
      // Instead: a separate Reconnect where the FIRST connect succeeds
      // (via a one-shot real server) and SUBSEQUENT connects fail.
      // That's more realistic for the maxAttempts contract.

      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final livePort = server.port;
      addTearDown(server.close);

      var connectCalls = 0;
      final r2 = Reconnect(
        delay: const Duration(milliseconds: 30),
        maxAttempts: 2,
        connect: () async {
          connectCalls += 1;
          if (connectCalls == 1) {
            final c = await Client.tcp(host: '127.0.0.1', port: livePort);
            await c.start(
              jid: parseJid('alice@example.com'),
              password: 'p',
            );
            return c;
          }
          // Subsequent attempts fail.
          throw StateError('synthetic connect failure $connectCalls');
        },
      );
      addTearDown(r2.stop);

      final first = await r2.start();

      Object? failedPayload;
      var errorCount = 0;
      r2.events.on('error', (Object? _, [Object? __]) => errorCount += 1);
      r2.events.on('failed', (Object? p, [Object? __]) {
        failedPayload ??= p;
      });

      await first.connection.disconnect();

      final dl = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(dl) && failedPayload == null) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      expect(failedPayload, isNotNull,
          reason: '"failed" should fire after maxAttempts errors');
      expect(errorCount, greaterThanOrEqualTo(2));
      expect(r2.current, isNull);
    });
  });
}
