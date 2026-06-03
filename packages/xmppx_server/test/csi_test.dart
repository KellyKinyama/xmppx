import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void _both(Server server, String a, String b) {
  server.rosterStore.put(
    a,
    RosterItem(jid: parseJid(b), subscription: Subscription.both),
  );
  server.rosterStore.put(
    b,
    RosterItem(jid: parseJid(a), subscription: Subscription.both),
  );
}

void main() {
  group('xmppx_server XEP-0352 client state indication', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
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

    test('<csi xmlns=urn:xmpp:csi:0/> advertised at bind features', () async {
      final a = await bind('alice@example.com', 'secret');
      final features = await waitFor(
        a.stanzas,
        (e) =>
            e.name == 'stream:features' &&
            e.getChild('bind') != null &&
            e.getChild('csi', nsCsi) != null,
      );
      expect(features, isNotNull);
    });

    test('inactive defers presence; active flushes it', () async {
      final a = await bind('alice@example.com', 'secret');
      final b = await bind('bob@example.com', 'hunter2');

      // Add bob<->alice subscription "both" so bob's presence reaches alice.
      _both(server, 'alice@example.com', 'bob@example.com');

      await a.client.send(Element('presence'));
      await b.client.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      a.stanzas.clear();

      // Alice goes inactive.
      await a.client.send(Element('inactive', {'xmlns': nsCsi}));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Bob updates presence; alice should NOT see it while inactive.
      await b.client.send(Element('presence')..c('show').t('away'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(
        a.stanzas.any(
          (e) => e.name == 'presence' && e.getChildText('show') == 'away',
        ),
        isFalse,
        reason: 'presence deferred while inactive',
      );

      // Alice goes active; deferred presence should be flushed.
      await a.client.send(Element('active', {'xmlns': nsCsi}));
      final delivered = await waitFor(
        a.stanzas,
        (e) => e.name == 'presence' && e.getChildText('show') == 'away',
      );
      expect(delivered, isNotNull);
    });

    test(
      'inactive defers chat-state-only message but not message-with-body',
      () async {
        final a = await bind('alice@example.com', 'secret');
        final b = await bind('bob@example.com', 'hunter2');
        await a.client.send(Element('presence'));
        await b.client.send(Element('presence'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        a.stanzas.clear();

        await a.client.send(Element('inactive', {'xmlns': nsCsi}));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Chat-state-only message: should be deferred.
        await b.client.send(
          Element('message', {'to': 'alice@example.com', 'type': 'chat'})
            ..c('composing', {'xmlns': nsChatStates}),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(
          a.stanzas.any(
            (e) =>
                e.name == 'message' &&
                e.getChild('composing', nsChatStates) != null,
          ),
          isFalse,
          reason: 'chat state deferred while inactive',
        );

        // Important message (body) should flush deferred + arrive immediately.
        await b.client.send(
          Element('message', {'to': 'alice@example.com', 'type': 'chat'})
            ..c('body').t('hello'),
        );
        // Both should now be present in alice's log.
        await waitFor(
          a.stanzas,
          (e) => e.name == 'message' && e.getChildText('body') == 'hello',
        );
        expect(
          a.stanzas.any(
            (e) =>
                e.name == 'message' &&
                e.getChild('composing', nsChatStates) != null,
          ),
          isTrue,
          reason: 'deferred chat state flushed before message-with-body',
        );
      },
    );

    test(
      'coalesces repeated presence from same contact while inactive',
      () async {
        final a = await bind('alice@example.com', 'secret');
        final b = await bind('bob@example.com', 'hunter2');
        _both(server, 'alice@example.com', 'bob@example.com');
        await a.client.send(Element('presence'));
        await b.client.send(Element('presence'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        a.stanzas.clear();

        await a.client.send(Element('inactive', {'xmlns': nsCsi}));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        await b.client.send(Element('presence')..c('show').t('away'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await b.client.send(Element('presence')..c('show').t('xa'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await b.client.send(Element('presence')..c('show').t('dnd'));
        await Future<void>.delayed(const Duration(milliseconds: 100));

        await a.client.send(Element('active', {'xmlns': nsCsi}));
        await Future<void>.delayed(const Duration(milliseconds: 200));

        final shows = a.stanzas
            .where((e) => e.name == 'presence')
            .map((e) => e.getChildText('show'))
            .where((s) => s != null)
            .toList();
        expect(
          shows,
          equals(['dnd']),
          reason: 'only most recent presence per contact survives coalesce',
        );
      },
    );
  });
}
