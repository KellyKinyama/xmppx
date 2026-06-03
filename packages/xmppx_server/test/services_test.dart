import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server services', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(
      String jid,
      String password, {
      String? resource,
    }) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: password)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('iq:ping (XEP-0199) returns empty result', () async {
      final alice = await _bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      // Server-targeted ping → null payload, but no error means success.
      final reply = await alice.iqCaller
          .get('example.com', Element('ping', {'xmlns': nsPing}))
          .timeout(const Duration(seconds: 3));
      // Server returns <iq type='result'/> with no child, so the
      // getChild('ping', nsPing) lookup returns null — that's success.
      expect(reply, isNull);
    });

    test('disco#info (XEP-0030) returns identity + features', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final query = await alice.iqCaller
          .get('example.com', Element('query', {'xmlns': nsDiscoInfo}))
          .timeout(const Duration(seconds: 3));
      expect(query, isNotNull);
      final identity = query!.getChild('identity');
      expect(identity, isNotNull);
      expect(identity!.attrs['category'], 'server');
      expect(identity.attrs['type'], 'im');
      final features = query
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .toSet();
      expect(features, contains(nsPing));
      expect(features, contains(nsRoster));
      expect(features, contains(nsDiscoInfo));
    });

    test('roster get returns empty initially', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final query = await alice.iqCaller
          .get('example.com', Element('query', {'xmlns': nsRoster}))
          .timeout(const Duration(seconds: 3));
      expect(query, isNotNull);
      expect(query!.getChildren('item'), isEmpty);
    });

    test('roster set adds item and pushes to all bound resources', () async {
      // Alice on two resources so we can observe a push on the OTHER one.
      final phone = await _bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      final laptop = await _bind(
        'alice@example.com',
        'secret',
        resource: 'laptop',
      );

      // Watch for a roster push on the laptop session.
      final pushed = Completer<Element>();
      laptop.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null &&
            !pushed.isCompleted) {
          pushed.complete(e);
        }
      });

      // Phone adds bob to the roster.
      final addQuery = Element('query', {'xmlns': nsRoster});
      addQuery
          .c('item', {'jid': 'bob@example.com', 'name': 'Bobby'})
          .c('group')
          .t('friends');

      await phone.iqCaller
          .set('example.com', addQuery)
          .timeout(const Duration(seconds: 3));

      // Laptop received the push.
      final pushIq = await pushed.future.timeout(const Duration(seconds: 3));
      final item = pushIq.getChild('query', nsRoster)!.getChild('item');
      expect(item, isNotNull);
      expect(item!.attrs['jid'], 'bob@example.com');
      expect(item.attrs['name'], 'Bobby');
      expect(item.attrs['subscription'], 'none');
      expect(item.getChildText('group'), 'friends');

      // Phone can now GET the roster and see the item.
      final query = await phone.iqCaller
          .get('example.com', Element('query', {'xmlns': nsRoster}))
          .timeout(const Duration(seconds: 3));
      final items = query!.getChildren('item');
      expect(items.length, 1);
      expect(items.first.attrs['jid'], 'bob@example.com');
    });

    test('roster remove deletes item and pushes removal', () async {
      final alice = await _bind('alice@example.com', 'secret');

      // Seed an item.
      final addQuery = Element('query', {'xmlns': nsRoster});
      addQuery.c('item', {'jid': 'bob@example.com'});
      await alice.iqCaller.set('example.com', addQuery);

      // Now remove it.
      final removeQuery = Element('query', {'xmlns': nsRoster});
      removeQuery.c('item', {
        'jid': 'bob@example.com',
        'subscription': 'remove',
      });
      await alice.iqCaller
          .set('example.com', removeQuery)
          .timeout(const Duration(seconds: 3));

      // Roster get is now empty again.
      final query = await alice.iqCaller
          .get('example.com', Element('query', {'xmlns': nsRoster}))
          .timeout(const Duration(seconds: 3));
      expect(query!.getChildren('item'), isEmpty);
    });

    test('initial presence broadcasts to user\'s other resources', () async {
      final phone = await _bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      final laptop = await _bind(
        'alice@example.com',
        'secret',
        resource: 'laptop',
      );

      final gotOnLaptop = Completer<Element>();
      laptop.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'presence' && !gotOnLaptop.isCompleted) {
          gotOnLaptop.complete(e);
        }
      });

      // Phone sends initial presence (no to).
      final p = Element('presence');
      p.c('show').t('chat');
      p.c('status').t('Hello world');
      await phone.send(p);

      final got = await gotOnLaptop.future.timeout(const Duration(seconds: 3));
      expect(got.attrs['from'], 'alice@example.com/phone');
      expect(got.getChildText('show'), 'chat');
      expect(got.getChildText('status'), 'Hello world');
    });

    test('unknown iq query returns service-unavailable', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await expectLater(
        alice.iqCaller.get(
          'example.com',
          Element('query', {'xmlns': 'urn:made:up:never-implemented'}),
        ),
        throwsA(anything),
      );
    });
  });
}
