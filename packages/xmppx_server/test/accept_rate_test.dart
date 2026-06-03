@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('per-IP TCP accept rate limit (C24 DoS guard)', () {
    test('excess accepts in a short window are dropped, even after close',
        () async {
      // Concurrency cap is generous; only the accept rate should fire.
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        maxConnectionsPerIp: 100,
        maxConnections: 100,
        maxAcceptsPerIp: 3,
        acceptWindow: const Duration(seconds: 5),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      var accepted = 0;
      var rateLimited = 0;
      server.events.on(
          'session', (Object? _, [Object? __]) => accepted++);
      server.events.on(
          'accept-rate-limit', (Object? _, [Object? __]) => rateLimited++);

      // Open 3 sockets up to the rate cap, immediately closing each so
      // the concurrent-cap stays at 0 — proves the rate cap is the
      // gate, not the concurrency cap.
      for (var i = 0; i < 3; i++) {
        final s = await Socket.connect('127.0.0.1', server.port);
        await s.close();
      }
      // 4th accept inside the same window must be refused.
      final overflow = await Socket.connect('127.0.0.1', server.port);
      await overflow.done
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      expect(rateLimited, greaterThanOrEqualTo(1));
    });
  });
}
