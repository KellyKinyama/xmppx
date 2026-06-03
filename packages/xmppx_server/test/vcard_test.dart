import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server vCard (XEP-0054)', () {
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

    Future<Client> _bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('get of own vCard returns an empty vCard when none stored', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final reply = await alice.iqCaller
          .get('example.com', Element('vCard', {'xmlns': nsVCard}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      expect(reply!.name, 'vCard');
      expect(reply.attrs['xmlns'], nsVCard);
      expect(reply.children, isEmpty);
    });

    test('set and get round-trips a vCard', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final vc = Element('vCard', {'xmlns': nsVCard});
      vc.c('FN').t('Alice Liddell');
      vc.c('NICKNAME').t('alice');
      await alice.iqCaller
          .set('example.com', vc)
          .timeout(const Duration(seconds: 3));

      final reply = await alice.iqCaller
          .get('example.com', Element('vCard', {'xmlns': nsVCard}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      expect(reply!.getChildText('FN'), 'Alice Liddell');
      expect(reply.getChildText('NICKNAME'), 'alice');
    });

    test("other user's vCard can be queried by bare JID", () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');

      final vc = Element('vCard', {'xmlns': nsVCard});
      vc.c('FN').t('Bobby Brown');
      await bob.iqCaller
          .set('example.com', vc)
          .timeout(const Duration(seconds: 3));

      final reply = await alice.iqCaller
          .get('bob@example.com', Element('vCard', {'xmlns': nsVCard}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      expect(reply!.getChildText('FN'), 'Bobby Brown');
    });
  });
}
