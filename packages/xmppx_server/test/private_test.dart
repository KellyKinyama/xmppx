import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server private XML storage (XEP-0049)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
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

    test('get of unknown payload returns empty placeholder', () async {
      final c = await _bind();
      final probe = Element('query', {'xmlns': nsPrivate});
      probe.c('storage', {'xmlns': 'storage:bookmarks'});
      final reply = await c.iqCaller
          .get('example.com', probe)
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      final stored = reply!.getChild('storage', 'storage:bookmarks');
      expect(stored, isNotNull);
      expect(stored!.children, isEmpty);
    });

    test('set persists payload and get returns the same XML', () async {
      final c = await _bind();
      final setQ = Element('query', {'xmlns': nsPrivate});
      final st = setQ.c('storage', {'xmlns': 'storage:bookmarks'});
      st.c('conference', {
        'jid': 'lounge@conference.example.com',
        'name': 'Lounge',
        'autojoin': 'true',
      });
      await c.iqCaller
          .set('example.com', setQ)
          .timeout(const Duration(seconds: 3));

      final getQ = Element('query', {'xmlns': nsPrivate});
      getQ.c('storage', {'xmlns': 'storage:bookmarks'});
      final reply = await c.iqCaller
          .get('example.com', getQ)
          .timeout(const Duration(seconds: 3));
      final stored = reply!.getChild('storage', 'storage:bookmarks');
      final conf = stored!.getChild('conference');
      expect(conf, isNotNull);
      expect(conf!.attrs['jid'], 'lounge@conference.example.com');
      expect(conf.attrs['autojoin'], 'true');
    });
  });
}
