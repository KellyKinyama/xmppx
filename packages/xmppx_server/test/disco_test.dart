import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server disco#items (XEP-0030)', () {
    late Server server;
    const conf = 'conference.example.com';

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind() async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('server disco#items advertises the MUC subdomain', () async {
      final c = await _bind();
      final reply = await c.iqCaller
          .get('example.com', Element('query', {'xmlns': nsDiscoItems}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      final items = reply!
          .getChildren('item')
          .map((i) => i.attrs['jid'])
          .toSet();
      expect(items, contains(conf));
    });

    test('MUC host disco#info has conference identity', () async {
      final c = await _bind();
      final reply = await c.iqCaller
          .get(conf, Element('query', {'xmlns': nsDiscoInfo}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      final identity = reply!.getChild('identity');
      expect(identity?.attrs['category'], 'conference');
      final features = reply
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .toSet();
      expect(features, contains(nsMuc));
    });

    test('MUC host disco#items lists active rooms', () async {
      final c = await _bind();
      // Join a room to make it visible.
      await c.send(
        Element('presence', {'to': 'lounge@$conf/Me'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final reply = await c.iqCaller
          .get(conf, Element('query', {'xmlns': nsDiscoItems}))
          .timeout(const Duration(seconds: 3));
      final items = reply!
          .getChildren('item')
          .map((i) => i.attrs['jid'])
          .toSet();
      expect(items, contains('lounge@$conf'));
    });

    test('per-room disco#items lists occupants', () async {
      final c = await _bind();
      await c.send(
        Element('presence', {'to': 'lounge@$conf/Me'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final reply = await c.iqCaller
          .get('lounge@$conf', Element('query', {'xmlns': nsDiscoItems}))
          .timeout(const Duration(seconds: 3));
      final items = reply!
          .getChildren('item')
          .map((i) => i.attrs['jid'])
          .toSet();
      expect(items, contains('lounge@$conf/Me'));
    });
  });
}
