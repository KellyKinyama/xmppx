import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server subscription-flood throttle', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    tearDown(() => server.close());

    test('subscribe requests beyond maxSubscriptionsPerSender are dropped '
        'and emit subscribe-throttle', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        maxSubscriptionsPerSender: 3,
        subscriptionWindow: const Duration(minutes: 1),
      );
      await server.listen(host: '127.0.0.1', port: 0);

      final throttled = <Object?>[];
      server.events.on('subscribe-throttle', (Object? e, [Object? _]) {
        throttled.add(e);
      });

      final alice = await bind('alice@example.com');
      for (var i = 0; i < 6; i++) {
        await alice.send(Element('presence', {
          'type': 'subscribe',
          'to': 'victim$i@example.com',
        }));
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // 3 allowed + 3 dropped.
      expect(throttled, hasLength(3));
    });

    test('a fresh sender is not affected by another sender\'s history',
        () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        maxSubscriptionsPerSender: 2,
        subscriptionWindow: const Duration(minutes: 1),
      );
      await server.listen(host: '127.0.0.1', port: 0);

      var throttled = 0;
      server.events.on('subscribe-throttle', (Object? _, [Object? __]) {
        throttled++;
      });

      final alice = await bind('alice@example.com');
      for (var i = 0; i < 4; i++) {
        await alice.send(Element('presence', {
          'type': 'subscribe',
          'to': 'victim$i@example.com',
        }));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(throttled, 2);

      final bob = await bind('bob@example.com');
      await bob.send(Element('presence', {
        'type': 'subscribe',
        'to': 'alice@example.com',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(throttled, 2);
    });
  });
}
