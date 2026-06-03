import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0157 server contact addresses', () {
    late Server server;

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    tearDown(() => server.close());

    Future<Element> queryServerInfo(Client c) async {
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await c.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      return reply.getChild('query', nsDiscoInfo)!;
    }

    test(
      'no contact addresses configured -> no <x/> form on disco#info',
      () async {
        server = Server(
          domain: 'example.com',
          userStore: UserStore.inMemory({'alice': 's'}),
        );
        await server.listen(host: '127.0.0.1', port: 0);
        final alice = await bind('alice@example.com', 's');
        final q = await queryServerInfo(alice);
        expect(q.getChild('x', nsXData), isNull);
      },
    );

    test('configured contact addresses appear as XEP-0128 dataform', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        contactAddresses: const {
          'admin-addresses': [
            'mailto:admin@example.com',
            'xmpp:admin@example.com',
          ],
          'abuse-addresses': ['mailto:abuse@example.com'],
          'support-addresses': [],
        },
      );
      await server.listen(host: '127.0.0.1', port: 0);

      final alice = await bind('alice@example.com', 's');
      final q = await queryServerInfo(alice);

      final x = q.getChild('x', nsXData);
      expect(x, isNotNull);
      expect(x!.attrs['type'], 'result');

      final fields = {
        for (final f in x.getChildren('field'))
          f.attrs['var']!: f.getChildren('value').map((v) => v.text).toList(),
      };

      expect(fields['FORM_TYPE'], equals([nsServerInfo]));
      expect(
        fields['admin-addresses'],
        equals(['mailto:admin@example.com', 'xmpp:admin@example.com']),
      );
      expect(fields['abuse-addresses'], equals(['mailto:abuse@example.com']));
      // Empty field is omitted entirely.
      expect(fields.containsKey('support-addresses'), isFalse);

      // FORM_TYPE field carries type=hidden.
      final formType = x
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'FORM_TYPE');
      expect(formType.attrs['type'], 'hidden');
    });
  });
}
