import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0184 message delivery receipts', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<({Client client, JID jid})> bindFull(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final j = await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return (client: c, jid: j);
    }

    test('server advertises urn:xmpp:receipts in disco#info', () async {
      final alice = await bind('alice@example.com', 'secret');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final features = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(features, contains(nsReceipts));
    });

    test('<request/> and <received/> pass through end-to-end', () async {
      final aliceR = await bindFull('alice@example.com', 'secret');
      final alice = aliceR.client;
      final aliceJid = aliceR.jid;
      final bob = await bind('bob@example.com', 'hunter2');

      final bobInbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') != null) {
          bobInbox.add(e);
        }
      });
      final aliceReceipts = <Element>[];
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('received', nsReceipts) != null) {
          aliceReceipts.add(e);
        }
      });

      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
        'id': 'msg-1',
      });
      m.c('body').t('please ack');
      m.c('request', {'xmlns': nsReceipts});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(bobInbox.length, 1);
      expect(bobInbox.first.getChild('request', nsReceipts), isNotNull);

      final ack = Element('message', {'to': aliceJid.toString()})
        ..c('received', {'xmlns': nsReceipts, 'id': 'msg-1'});
      await bob.send(ack);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(aliceReceipts.length, 1);
      expect(
        aliceReceipts.first.getChild('received', nsReceipts)!.attrs['id'],
        'msg-1',
      );
    });
  });
}
