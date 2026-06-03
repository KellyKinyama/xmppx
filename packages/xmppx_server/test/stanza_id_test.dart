import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0359 unique and stable stanza ids', () {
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

    test('disco#info advertises urn:xmpp:sid:0', () async {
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
      expect(features, contains(nsSid));
    });

    test(
      'server stamps <stanza-id by=domain/> on routed chat messages',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        final bob = await bind('bob@example.com', 'hunter2');

        final bobInbox = <Element>[];
        bob.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element &&
              e.name == 'message' &&
              e.getChildText('body') != null) {
            bobInbox.add(e);
          }
        });

        final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi');
        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(bobInbox.length, 1);
        final sid = bobInbox.first.getChild('stanza-id', nsSid);
        expect(sid, isNotNull);
        expect(sid!.attrs['by'], 'example.com');
        expect(sid.attrs['id'], isNotEmpty);
      },
    );

    test(
      'does not double-stamp when client already added domain stanza-id',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        final bob = await bind('bob@example.com', 'hunter2');

        final bobInbox = <Element>[];
        bob.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element &&
              e.name == 'message' &&
              e.getChildText('body') != null) {
            bobInbox.add(e);
          }
        });

        final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi')
          ..c('stanza-id', {
            'xmlns': nsSid,
            'by': 'example.com',
            'id': 'preexisting',
          });
        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(bobInbox.length, 1);
        final stamps = bobInbox.first
            .getChildren('stanza-id', nsSid)
            .where((e) => e.attrs['by'] == 'example.com')
            .toList();
        expect(stamps.length, 1);
        expect(stamps.first.attrs['id'], 'preexisting');
      },
    );
  });
}
