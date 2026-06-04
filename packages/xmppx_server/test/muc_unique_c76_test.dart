import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0307 muc#unique', () {
    late Server server;
    const conf = 'conference.example.com';
    const nsUnique = 'http://jabber.org/protocol/muc#unique';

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
        userStore: UserStore.inMemory({'alice': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('<unique/> IQ returns a non-empty room localpart', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': conf});
      iq.c('unique', {'xmlns': nsUnique});
      final reply = await alice.iqCaller.request(iq);
      expect(reply.attrs['type'], 'result');
      final u = reply.getChild('unique', nsUnique);
      expect(u, isNotNull);
      expect(u!.text.isNotEmpty, isTrue);
      expect(u.text.length, greaterThanOrEqualTo(8));
    });

    test('two <unique/> requests yield distinct names', () async {
      final alice = await bind('alice@example.com');
      Future<String> ask() async {
        final iq = Element('iq', {'type': 'get', 'to': conf});
        iq.c('unique', {'xmlns': nsUnique});
        final r = await alice.iqCaller.request(iq);
        return r.getChild('unique', nsUnique)!.text;
      }

      final a = await ask();
      final b = await ask();
      expect(a, isNot(equals(b)));
    });

    test('service disco#info advertises muc#unique feature', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': conf});
      iq.c('query', {'xmlns': 'http://jabber.org/protocol/disco#info'});
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', 'http://jabber.org/protocol/disco#info')!;
      final vars = q
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .toList();
      expect(vars, contains(nsUnique));
    });
  });
}
