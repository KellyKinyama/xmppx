import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0237 roster versioning', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<({Client client, List<Element> stanzas})> bind(
      String jid,
      String pw,
    ) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final stanzas = <Element>[];
      c.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element) stanzas.add(e);
      });
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return (client: c, stanzas: stanzas);
    }

    Future<Element> waitFor(
      List<Element> log,
      bool Function(Element) pred, {
      Duration timeout = const Duration(seconds: 2),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        for (final e in log) {
          if (pred(e)) return e;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      throw TimeoutException('no matching element');
    }

    test(
      '<ver xmlns=urn:xmpp:features:rosterver/> advertised at bind',
      () async {
        final a = await bind('alice@example.com', 'secret');
        final features = await waitFor(
          a.stanzas,
          (e) =>
              e.name == 'stream:features' &&
              e.getChild('bind') != null &&
              e.getChild('ver', nsRosterVer) != null,
        );
        expect(features, isNotNull);
      },
    );

    test('roster get returns <query ver="N"> and bumps on push', () async {
      final a = await bind('alice@example.com', 'secret');
      a.stanzas.clear();
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'r1'})
          ..c('query', {'xmlns': nsRoster}),
      );
      final res = await waitFor(
        a.stanzas,
        (e) => e.name == 'iq' && e.attrs['id'] == 'r1',
      );
      final q = res.getChild('query', nsRoster)!;
      expect(q.attrs['ver'], '0');

      // Add a contact via roster set; version bumps to 1.
      a.stanzas.clear();
      await a.client.send(
        Element('iq', {'type': 'set', 'id': 's1'})
          ..c('query', {
            'xmlns': nsRoster,
          }).c('item', {'jid': 'bob@example.com', 'name': 'Bob'}),
      );
      final push = await waitFor(
        a.stanzas,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null,
      );
      expect(push.getChild('query', nsRoster)!.attrs['ver'], '1');

      // GET again → ver=1.
      a.stanzas.clear();
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'r2'})
          ..c('query', {'xmlns': nsRoster}),
      );
      final res2 = await waitFor(
        a.stanzas,
        (e) => e.name == 'iq' && e.attrs['id'] == 'r2',
      );
      expect(res2.getChild('query', nsRoster)!.attrs['ver'], '1');
    });

    test('matching ver returns empty result (no <query/>)', () async {
      final a = await bind('alice@example.com', 'secret');
      // Seed one item so version is 1.
      server.rosterStore.put(
        'alice@example.com',
        RosterItem(jid: parseJid('bob@example.com')),
      );
      a.stanzas.clear();
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'r3'})
          ..c('query', {'xmlns': nsRoster, 'ver': '1'}),
      );
      final res = await waitFor(
        a.stanzas,
        (e) => e.name == 'iq' && e.attrs['id'] == 'r3',
      );
      expect(res.attrs['type'], 'result');
      expect(
        res.getChild('query', nsRoster),
        isNull,
        reason: 'empty result when client ver matches',
      );
    });

    test('mismatched ver returns full roster with current ver', () async {
      final a = await bind('alice@example.com', 'secret');
      server.rosterStore.put(
        'alice@example.com',
        RosterItem(jid: parseJid('bob@example.com')),
      );
      a.stanzas.clear();
      await a.client.send(
        Element('iq', {'type': 'get', 'id': 'r4'})
          ..c('query', {'xmlns': nsRoster, 'ver': 'stale'}),
      );
      final res = await waitFor(
        a.stanzas,
        (e) => e.name == 'iq' && e.attrs['id'] == 'r4',
      );
      final q = res.getChild('query', nsRoster)!;
      expect(q.attrs['ver'], '1');
      expect(q.getChildren('item').length, 1);
    });
  });
}
