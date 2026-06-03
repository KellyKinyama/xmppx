@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('SASL brute-force throttle (C17)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'correct'}),
        maxAuthFailuresPerIp: 3,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('correct credentials still work after cap-1 failed attempts',
        () async {
      for (var i = 0; i < 2; i++) {
        final c = await Client.tcp(host: '127.0.0.1', port: server.port);
        await expectLater(
          c.start(jid: parseJid('alice@example.com'), password: 'wrong'),
          throwsA(anything),
        );
        await c.stop(timeout: const Duration(milliseconds: 200));
      }
      final ok = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(
        () => ok.stop(timeout: const Duration(milliseconds: 500)),
      );
      final j = await ok
          .start(jid: parseJid('alice@example.com'), password: 'correct')
          .timeout(const Duration(seconds: 5));
      expect(j.local, 'alice');
    });

    test('exceeding failure cap blocks further auth attempts from same IP',
        () async {
      var throttled = 0;
      server.events
          .on('auth-throttle', (Object? _, [Object? __]) => throttled++);

      for (var i = 0; i < 3; i++) {
        final c = await Client.tcp(host: '127.0.0.1', port: server.port);
        await expectLater(
          c.start(jid: parseJid('alice@example.com'), password: 'wrong'),
          throwsA(anything),
        );
        await c.stop(timeout: const Duration(milliseconds: 200));
      }
      expect(throttled, greaterThanOrEqualTo(1));

      // The next attempt — even with the CORRECT password — must be
      // refused because the IP is throttled.
      final blocked =
          await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(
        () => blocked.stop(timeout: const Duration(milliseconds: 500)),
      );
      await expectLater(
        blocked
            .start(jid: parseJid('alice@example.com'), password: 'correct')
            .timeout(const Duration(seconds: 3)),
        throwsA(anything),
      );
    });
  });
}
