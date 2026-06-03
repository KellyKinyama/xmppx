import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0231 Bits of Binary', () {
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

    test('disco#info advertises urn:xmpp:bob', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var'])
          .toList();
      expect(feats, contains(nsBob));
    });

    test('configured cid is returned with type and base64 payload', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        bobBlobs: const {
          'sha1+abc@bob.xmpp.org': BobBlob(
            type: 'image/png',
            base64: 'iVBORw0KGgo=',
            maxAge: 3600,
          ),
        },
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('data', {'xmlns': nsBob, 'cid': 'sha1+abc@bob.xmpp.org'});
      final reply = await alice.iqCaller.request(iq);
      final data = reply.getChild('data', nsBob)!;
      expect(data.attrs['cid'], 'sha1+abc@bob.xmpp.org');
      expect(data.attrs['type'], 'image/png');
      expect(data.attrs['max-age'], '3600');
      expect(data.text, 'iVBORw0KGgo=');
    });

    test('unknown cid returns item-not-found', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('data', {'xmlns': nsBob, 'cid': 'sha1+missing@bob.xmpp.org'});
      await expectLater(alice.iqCaller.request(iq), throwsA(anything));
    });
  });
}
