import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0317 Hats', () {
    late Server server;
    const conf = 'conference.example.com';

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    tearDown(() => server.close());

    test('disco#info on a room advertises nsHats', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'room@$conf'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var']);
      expect(feats, contains(nsHats));
    });

    test('self-presence on join carries configured hats', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        mucService: MucService(
          host: conf,
          hats: const {
            'r@$conf/Alice': [
              Hat(uri: 'urn:example:hats:teacher', title: 'Teacher'),
              Hat(uri: 'urn:example:hats:admin'),
            ],
          },
        ),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final self = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'presence') {
          final x = e.getChild('x', nsMucUser);
          final selfCode =
              x
                  ?.getChildren('status')
                  .whereType<Element>()
                  .any((s) => s.attrs['code'] == '110') ??
              false;
          if (selfCode && !self.isCompleted) self.complete(e);
        }
      });

      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );

      final p = await self.future.timeout(const Duration(seconds: 3));
      final hats = p.getChild('hats', nsHats);
      expect(hats, isNotNull);
      final entries = hats!.getChildren('hat').whereType<Element>().toList();
      expect(entries, hasLength(2));
      expect(entries.first.attrs['uri'], 'urn:example:hats:teacher');
      expect(entries.first.attrs['title'], 'Teacher');
      expect(entries.last.attrs['uri'], 'urn:example:hats:admin');
      expect(entries.last.attrs.containsKey('title'), isFalse);
    });

    test('joiner sees existing occupants\' hats', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(
          host: conf,
          hats: const {
            'r@$conf/Alice': [Hat(uri: 'urn:example:hats:teacher')],
          },
        ),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final bob = await bind('bob@example.com');
      final aliceFromBob = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$conf/Alice' &&
            !aliceFromBob.isCompleted) {
          aliceFromBob.complete(e);
        }
      });
      await bob.send(
        Element('presence', {'to': 'r@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );

      final p = await aliceFromBob.future.timeout(const Duration(seconds: 3));
      final hats = p.getChild('hats', nsHats);
      expect(hats, isNotNull);
      final entries = hats!.getChildren('hat').whereType<Element>().toList();
      expect(entries, hasLength(1));
      expect(entries.first.attrs['uri'], 'urn:example:hats:teacher');
    });

    test('occupant without hats configured -> no <hats/>', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final self = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'presence') {
          final x = e.getChild('x', nsMucUser);
          final selfCode =
              x
                  ?.getChildren('status')
                  .whereType<Element>()
                  .any((s) => s.attrs['code'] == '110') ??
              false;
          if (selfCode && !self.isCompleted) self.complete(e);
        }
      });
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      final p = await self.future.timeout(const Duration(seconds: 3));
      expect(p.getChild('hats', nsHats), isNull);
    });
  });
}
