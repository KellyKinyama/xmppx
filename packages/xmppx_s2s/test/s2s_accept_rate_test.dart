@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('S2S per-IP TCP accept rate limit (C25 DoS guard)', () {
    test('excess accepts in a short window are dropped, even after close',
        () async {
      final srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      addTearDown(srv.close);

      final s2s = S2SManager(
        server: srv,
        secret: 's',
        maxConnections: 100,
        maxConnectionsPerIp: 100,
        maxAcceptsPerIp: 3,
        acceptWindow: const Duration(seconds: 5),
      );
      final port = await s2s.listen(host: '127.0.0.1', port: 0);
      addTearDown(s2s.close);

      var rateLimited = 0;
      srv.events.on(
        's2s-accept-rate-limit',
        (Object? _, [Object? __]) => rateLimited++,
      );

      // Open + immediately close 3 sockets so the concurrency counter
      // never sits above 0 — proves the rate cap is the gate.
      for (var i = 0; i < 3; i++) {
        final s = await Socket.connect('127.0.0.1', port);
        await s.close();
      }
      // 4th accept inside the window must be refused.
      final overflow = await Socket.connect('127.0.0.1', port);
      await overflow.done
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      expect(rateLimited, greaterThanOrEqualTo(1));
    });
  });
}
