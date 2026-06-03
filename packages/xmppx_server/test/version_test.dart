import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0092 software version', () {
    Future<Element> querySoftware(Server server) async {
      final alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsVersion});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      return reply.getChild('query', nsVersion)!;
    }

    test('defaults are xmppx / 0.1.0 / current OS', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final q = await querySoftware(server);
      expect(q.getChildText('name'), 'xmppx');
      expect(q.getChildText('version'), '0.1.0');
      expect(q.getChildText('os'), isNotNull);
      expect(q.getChildText('os')!.isNotEmpty, isTrue);
    });

    test('ctor overrides are reflected', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
        softwareName: 'TestBot',
        softwareVersion: '9.9.9',
        softwareOs: 'TestOS',
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final q = await querySoftware(server);
      expect(q.getChildText('name'), 'TestBot');
      expect(q.getChildText('version'), '9.9.9');
      expect(q.getChildText('os'), 'TestOS');
    });
  });
}
