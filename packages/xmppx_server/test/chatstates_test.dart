import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0085 chat states', () {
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

    test('server advertises chatstates in disco#info', () async {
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
      expect(features, contains(nsChatStates));
    });

    test('<composing/> notification passes through to recipient', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final bobNotices = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('composing', nsChatStates) != null) {
          bobNotices.add(e);
        }
      });

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('composing', {'xmlns': nsChatStates});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(bobNotices.length, 1);
      expect(bobNotices.first.getChild('composing', nsChatStates), isNotNull);
    });
  });
}
