import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0410 MUC self-ping', () {
    late Server server;
    const conf = 'conference.example.com';

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element ping(String to) {
      final iq = Element('iq', {'type': 'get', 'to': to});
      iq.c('ping', {'xmlns': nsPing});
      return iq;
    }

    test('self-ping returns result when occupant is still joined', () async {
      final alice = await bind('alice@example.com');
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final r = await alice.iqCaller.request(ping('r@$conf/Alice'));
      expect(r.attrs['type'], 'result');
    });

    test('self-ping returns not-acceptable when not joined', () async {
      final alice = await bind('alice@example.com');
      // Create the room with bob so it exists, but alice does NOT join.
      final bob = await bind('bob@example.com');
      await bob.send(
        Element('presence', {'to': 'r@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      await expectLater(
        alice.iqCaller.request(ping('r@$conf/Alice')),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'not-acceptable',
          ),
        ),
      );
    });

    test('self-ping with someone else\'s nick is not-acceptable', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await bob.send(
        Element('presence', {'to': 'r@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // Alice pings r@conf/Bob — that's Bob's resource, not hers.
      await expectLater(
        alice.iqCaller.request(ping('r@$conf/Bob')),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'not-acceptable',
          ),
        ),
      );
    });
  });
}
