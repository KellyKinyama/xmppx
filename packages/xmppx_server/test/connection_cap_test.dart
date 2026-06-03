@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('per-IP connection cap (C16 DoS guard)', () {
    test('excess concurrent connections from one IP are dropped', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        maxConnectionsPerIp: 3,
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      var dropped = 0;
      server.events.on('rate-limit', (Object? _, [Object? __]) => dropped++);

      // Open three sockets up to the cap and keep them alive.
      final live = <Socket>[];
      for (var i = 0; i < 3; i++) {
        live.add(await Socket.connect('127.0.0.1', server.port));
      }
      // Fourth connection from the same IP must be terminated immediately.
      final overflow = await Socket.connect('127.0.0.1', server.port);
      // Wait for the server to drop it.
      await overflow.done.timeout(const Duration(seconds: 2),
          onTimeout: () => null);
      expect(dropped, greaterThanOrEqualTo(1));
      for (final s in live) {
        await s.close();
      }
    });

    test('global cap also drops excess connections', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        maxConnections: 2,
        maxConnectionsPerIp: 100,
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      var dropped = 0;
      server.events.on('rate-limit', (Object? _, [Object? __]) => dropped++);

      final live = <Socket>[
        await Socket.connect('127.0.0.1', server.port),
        await Socket.connect('127.0.0.1', server.port),
      ];
      final overflow = await Socket.connect('127.0.0.1', server.port);
      await overflow.done.timeout(const Duration(seconds: 2),
          onTimeout: () => null);
      expect(dropped, greaterThanOrEqualTo(1));
      for (final s in live) {
        await s.close();
      }
    });
  });
}
