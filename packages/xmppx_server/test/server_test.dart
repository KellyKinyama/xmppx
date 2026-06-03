import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server end-to-end', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('PLAIN auth + bind reaches online', () async {
      final client = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(
        () => client.stop(timeout: const Duration(milliseconds: 500)),
      );

      final boundJid = await client
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));

      expect(boundJid.local, 'alice');
      expect(boundJid.domain, 'example.com');
      expect(boundJid.resource, isNotEmpty);
      expect(client.connection.state.name, 'online');
      expect(server.sessions.length, 1);
    });

    test('wrong password fails with sasl error', () async {
      final client = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(
        () => client.stop(timeout: const Duration(milliseconds: 500)),
      );

      await expectLater(
        client.start(jid: parseJid('alice@example.com'), password: 'wrong'),
        throwsA(anything),
      );
    });

    test('routes a message between two bound sessions', () async {
      // Alice
      final alice = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: 'phone',
      );
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      final aliceJid = await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));
      expect(aliceJid.resource, 'phone');

      // Bob
      final bob = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: 'laptop',
      );
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final bobJid = await bob
          .start(jid: parseJid('bob@example.com'), password: 'hunter2')
          .timeout(const Duration(seconds: 5));
      expect(bobJid.toString(), 'bob@example.com/laptop');

      // Bob listens for a stanza.
      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && !got.isCompleted) {
          got.complete(e);
        }
      });

      // Alice sends a message addressed to Bob's bare JID.
      final msg = Element('message', {'to': 'bob@example.com', 'type': 'chat'});
      msg.c('body').t('hello from alice');
      await alice.send(msg);

      final received = await got.future.timeout(const Duration(seconds: 3));
      expect(received.attrs['from'], 'alice@example.com/phone');
      expect(received.attrs['to'], 'bob@example.com');
      expect(received.getChildText('body'), 'hello from alice');
    });
  });
}
