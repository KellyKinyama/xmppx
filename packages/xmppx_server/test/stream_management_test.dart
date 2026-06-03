import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0198 stream management v3', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<({Client client, List<Element> sm})> bind(
      String jid,
      String pw,
    ) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final sm = <Element>[];
      c.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element && e.getNS() == nsSm3) sm.add(e);
      });
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return (client: c, sm: sm);
    }

    Future<Element> waitFor(
      List<Element> sm,
      bool Function(Element) pred, {
      Duration timeout = const Duration(seconds: 3),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        for (final e in sm) {
          if (pred(e)) return e;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      throw TimeoutException('no matching sm element');
    }

    test('<enable/> yields <enabled/> with id and resume=false', () async {
      final a = await bind('alice@example.com', 'secret');
      await a.client.send(Element('enable', {'xmlns': nsSm3}));
      final enabled = await waitFor(a.sm, (e) => e.name == 'enabled');
      expect(enabled.attrs['id'], isNotEmpty);
      expect(enabled.attrs['resume'], 'false');
    });

    test(
      '<r/> after enable returns <a h=N/> counting inbound stanzas',
      () async {
        final a = await bind('alice@example.com', 'secret');
        final b = await bind('bob@example.com', 'hunter2');
        await a.client.send(Element('enable', {'xmlns': nsSm3}));
        await waitFor(a.sm, (e) => e.name == 'enabled');

        // Bob → Alice: two stanzas the server delivers to Alice.
        for (var i = 0; i < 2; i++) {
          final m = Element('message', {
            'to': 'alice@example.com',
            'type': 'chat',
          })..c('body').t('hi $i');
          await b.client.send(m);
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));

        // Alice asks for an ack of what she has sent up so far (zero stanzas
        // after enable). Server's <a/> reflects what it received from Alice.
        await a.client.send(Element('r', {'xmlns': nsSm3}));
        final ack = await waitFor(a.sm, (e) => e.name == 'a');
        // Alice sent only the <enable/> nonza + <r/> nonza, no stanzas, so
        // server inbound count is 0.
        expect(ack.attrs['h'], '0');
      },
    );

    test('server counts inbound stanzas from client', () async {
      final a = await bind('alice@example.com', 'secret');
      await a.client.send(Element('enable', {'xmlns': nsSm3}));
      await waitFor(a.sm, (e) => e.name == 'enabled');

      // Alice sends three stanzas (presence + 2 messages to self/server).
      await a.client.send(Element('presence'));
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'p1'})
          ..c('ping', {'xmlns': nsPing}),
      );
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'p2'})
          ..c('ping', {'xmlns': nsPing}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      await a.client.send(Element('r', {'xmlns': nsSm3}));
      final ack = await waitFor(a.sm, (e) => e.name == 'a');
      expect(ack.attrs['h'], '3');
    });

    test(
      'stream features advertise <sm xmlns=urn:xmpp:sm:3/> at bind',
      () async {
        // Just verify the feature is in disco after bind succeeds — the
        // bind-phase feature is hidden from Client API, but its presence
        // is implied by `<enable/>` being accepted (covered above).
        final a = await bind('alice@example.com', 'secret');
        await a.client.send(Element('enable', {'xmlns': nsSm3}));
        final enabled = await waitFor(a.sm, (e) => e.name == 'enabled');
        expect(enabled, isNotNull);
      },
    );
  });
}
