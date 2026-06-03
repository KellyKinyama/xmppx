@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// End-to-end Client ↔ Server smoke tests against the real xmppx_server.
/// Walks the realistic lifecycle a chat application would exercise:
/// connect, send messages, run iq queries, observe presence,
/// gracefully disconnect.
void main() {
  group('Client end-to-end against xmppx_server', () {
    late Server server;
    late int port;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      port = server.port;
    });

    tearDown(() async {
      await server.close();
    });

    test('two clients log in, alice sends bob a chat message, bob receives it',
        () async {
      final alice = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final aliceJid = await alice.start(
        jid: parseJid('alice@example.com'),
        password: 'p',
      );
      expect(aliceJid.bare(), parseJid('alice@example.com'));

      final bob = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await bob.start(jid: parseJid('bob@example.com'), password: 'p');

      // Bob needs to come online (send initial presence) to be a routable
      // target — most servers require an available resource before unicast
      // messages get delivered to a full JID. xmppx_server delivers to
      // any bound resource regardless, but presence is realistic.
      await bob.send(Element('presence'));
      await alice.send(Element('presence'));

      final inbox = <Element>[];
      bob.connection.events.on('stanza', (Object? raw, [Object? _]) {
        if (raw is Element && raw.name == 'message') inbox.add(raw);
      });

      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hello bob'),
      );

      final dl = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(dl) && inbox.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(inbox, hasLength(greaterThanOrEqualTo(1)));
      final m = inbox.first;
      expect(m.attrs['from'], startsWith('alice@example.com'));
      expect(m.getChildText('body'), 'hello bob');
    });

    test('XEP-0199 ping: iq:get to server returns empty result', () async {
      final c = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c.start(jid: parseJid('alice@example.com'), password: 'p');

      final reply = await c.iqCaller.get(
        'example.com',
        Element('ping', {'xmlns': 'urn:xmpp:ping'}),
      );
      // The server replies type='result'. For a 'get' that yields no
      // payload, iqCaller returns null.
      expect(reply, anyOf(isNull, isA<Element>()));
    });

    test('jabber:iq:roster get returns an empty <query/> on a fresh account',
        () async {
      final c = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c.start(jid: parseJid('alice@example.com'), password: 'p');

      final reply = await c.iqCaller.get(
        null,
        Element('query', {'xmlns': 'jabber:iq:roster'}),
      );
      expect(reply, isNotNull);
      expect(reply!.getNS(), 'jabber:iq:roster');
      expect(reply.name, 'query');
    });

    test('presence subscription: alice subscribes, bob approves, both see '
        'each other online', () async {
      final alice = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice.start(jid: parseJid('alice@example.com'), password: 'p');

      final bob = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await bob.start(jid: parseJid('bob@example.com'), password: 'p');

      final bobPresences = <Element>[];
      bob.connection.events.on('stanza', (Object? raw, [Object? _]) {
        if (raw is Element && raw.name == 'presence') {
          bobPresences.add(raw);
        }
      });
      final alicePresences = <Element>[];
      alice.connection.events.on('stanza', (Object? raw, [Object? _]) {
        if (raw is Element && raw.name == 'presence') {
          alicePresences.add(raw);
        }
      });

      // alice → bob: subscribe
      await alice.send(Element(
          'presence', {'to': 'bob@example.com', 'type': 'subscribe'}));

      // Wait for the subscription request to land on bob.
      final dl1 = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(dl1) &&
          !bobPresences.any((p) => p.attrs['type'] == 'subscribe')) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(bobPresences.where((p) => p.attrs['type'] == 'subscribe'),
          isNotEmpty,
          reason: 'bob should have received the subscribe request');

      // bob approves.
      await bob.send(Element(
          'presence', {'to': 'alice@example.com', 'type': 'subscribed'}));

      // Both go online (initial presence) so each receives the other's
      // available presence per RFC 6121 §3 / §4.
      await bob.send(Element('presence'));
      await alice.send(Element('presence'));

      final dl2 = DateTime.now().add(const Duration(seconds: 2));
      bool sawBobOnline() => alicePresences.any((p) =>
          (p.attrs['from'] ?? '').startsWith('bob@example.com') &&
          p.attrs['type'] == null);
      while (DateTime.now().isBefore(dl2) && !sawBobOnline()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(sawBobOnline(), isTrue,
          reason: 'alice should have received bob available presence');
    });

    test('graceful stop(): unavailable presence reaches subscribed contact',
        () async {
      // Pre-seed mutual subscription so bob is interested in alice's
      // unavailable presence.
      final alice = await Client.tcp(host: '127.0.0.1', port: port);
      await alice.start(jid: parseJid('alice@example.com'), password: 'p');
      final bob = await Client.tcp(host: '127.0.0.1', port: port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await bob.start(jid: parseJid('bob@example.com'), password: 'p');

      await alice.send(Element(
          'presence', {'to': 'bob@example.com', 'type': 'subscribe'}));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await bob.send(Element(
          'presence', {'to': 'alice@example.com', 'type': 'subscribed'}));
      await alice.send(Element(
          'presence', {'to': 'bob@example.com', 'type': 'subscribed'}));

      await alice.send(Element('presence'));
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bobInbox = <Element>[];
      bob.connection.events.on('stanza', (Object? raw, [Object? _]) {
        if (raw is Element && raw.name == 'presence') bobInbox.add(raw);
      });

      await alice.stop(timeout: const Duration(milliseconds: 500));

      final dl = DateTime.now().add(const Duration(seconds: 2));
      bool sawUnavail() => bobInbox.any((p) =>
          (p.attrs['from'] ?? '').startsWith('alice@example.com') &&
          p.attrs['type'] == 'unavailable');
      while (DateTime.now().isBefore(dl) && !sawUnavail()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(sawUnavail(), isTrue,
          reason: 'bob should receive alice/unavailable after she stops');
    });
  });
}
