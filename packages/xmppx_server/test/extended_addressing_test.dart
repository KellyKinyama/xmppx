import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0033 Extended Stanza Addressing', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({
          'alice': 'a',
          'bob': 'b',
          'carol': 'c',
          'dave': 'd',
        }),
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

    List<Element> collect(Client c) {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') out.add(e);
      });
      return out;
    }

    test('to + cc fan out, both see both addresses', () async {
      final alice = await bind('alice@example.com', 'a');
      final bob = await bind('bob@example.com', 'b');
      final carol = await bind('carol@example.com', 'c');
      final bobIn = collect(bob);
      final carolIn = collect(carol);

      final m = Element('message', {'type': 'chat', 'to': 'example.com'});
      final addrs = m.c('addresses', {'xmlns': nsAddress});
      addrs.c('address', {'type': 'to', 'jid': 'bob@example.com'});
      addrs.c('address', {'type': 'cc', 'jid': 'carol@example.com'});
      m.c('body').t('hi all');

      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(bobIn.length, 1);
      expect(carolIn.length, 1);
      for (final inbox in [bobIn.first, carolIn.first]) {
        final a = inbox.getChild('addresses', nsAddress);
        expect(a, isNotNull);
        final types = a!
            .getChildren('address')
            .map((e) => '${e.attrs['type']}:${e.attrs['jid']}')
            .toSet();
        expect(types, equals({'to:bob@example.com', 'cc:carol@example.com'}));
      }
    });

    test(
      'bcc hidden from to/cc recipients; each bcc sees only itself',
      () async {
        final alice = await bind('alice@example.com', 'a');
        final bob = await bind('bob@example.com', 'b');
        final carol = await bind('carol@example.com', 'c');
        final dave = await bind('dave@example.com', 'd');
        final bobIn = collect(bob);
        final carolIn = collect(carol);
        final daveIn = collect(dave);

        final m = Element('message', {'type': 'chat', 'to': 'example.com'});
        final addrs = m.c('addresses', {'xmlns': nsAddress});
        addrs.c('address', {'type': 'to', 'jid': 'bob@example.com'});
        addrs.c('address', {'type': 'bcc', 'jid': 'carol@example.com'});
        addrs.c('address', {'type': 'bcc', 'jid': 'dave@example.com'});
        m.c('body').t('shh');

        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(bobIn.length, 1);
        expect(carolIn.length, 1);
        expect(daveIn.length, 1);

        // Bob (to) sees only the to address; no bcc leaked.
        final bobAddrs = bobIn.first
            .getChild('addresses', nsAddress)!
            .getChildren('address')
            .map((e) => '${e.attrs['type']}:${e.attrs['jid']}')
            .toList();
        expect(bobAddrs, equals(['to:bob@example.com']));

        // Carol (bcc) sees to + her own bcc, NOT dave.
        final carolAddrs = carolIn.first
            .getChild('addresses', nsAddress)!
            .getChildren('address')
            .map((e) => '${e.attrs['type']}:${e.attrs['jid']}')
            .toSet();
        expect(
          carolAddrs,
          equals({'to:bob@example.com', 'bcc:carol@example.com'}),
        );

        // Dave (bcc) likewise.
        final daveAddrs = daveIn.first
            .getChild('addresses', nsAddress)!
            .getChildren('address')
            .map((e) => '${e.attrs['type']}:${e.attrs['jid']}')
            .toSet();
        expect(
          daveAddrs,
          equals({'to:bob@example.com', 'bcc:dave@example.com'}),
        );
      },
    );

    test('body and other extensions are preserved on each copy', () async {
      final alice = await bind('alice@example.com', 'a');
      final bob = await bind('bob@example.com', 'b');
      final carol = await bind('carol@example.com', 'c');
      final bobIn = collect(bob);
      final carolIn = collect(carol);

      final m = Element('message', {'type': 'chat', 'to': 'example.com'});
      final addrs = m.c('addresses', {'xmlns': nsAddress});
      addrs.c('address', {'type': 'to', 'jid': 'bob@example.com'});
      addrs.c('address', {'type': 'to', 'jid': 'carol@example.com'});
      m.c('body').t('hello fans');
      m.c('encryption', {'xmlns': nsEme, 'namespace': 'urn:xmpp:omemo:2'});

      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(bobIn.first.getChildText('body'), 'hello fans');
      expect(carolIn.first.getChildText('body'), 'hello fans');
      expect(bobIn.first.getChild('encryption', nsEme), isNotNull);
      expect(carolIn.first.getChild('encryption', nsEme), isNotNull);
    });
  });
}
