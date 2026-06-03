import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String _nsTune = 'http://jabber.org/protocol/tune';

/// Subscribe alice ↔ bob both directions so PEP notifications flow.
Future<void> _both(Server s, String a, String b) async {
  s.rosterStore.put(
    a,
    RosterItem(jid: parseJid(b), subscription: Subscription.both),
  );
  s.rosterStore.put(
    b,
    RosterItem(jid: parseJid(a), subscription: Subscription.both),
  );
}

Future<Element> _waitForMsg(
  Client c,
  bool Function(Element) pred, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final completer = Completer<Element>();
  late void Function(Object?, [Object?]) handler;
  handler = (Object? raw, [Object? _]) {
    if (raw is Element && !completer.isCompleted && pred(raw)) {
      completer.complete(raw);
      c.events.off('stanza', handler);
    }
  };
  c.events.on('stanza', handler);
  return completer.future.timeout(timeout, onTimeout: () {
    c.events.off('stanza', handler);
    throw TimeoutException('no matching stanza');
  });
}

void main() {
  group('XEP-0163 PEP', () {
    late Server server;
    late Client alice;
    late Client bob;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      await _both(server, 'alice@example.com', 'bob@example.com');

      alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      await alice
          .start(jid: parseJid('alice@example.com'), password: 'p')
          .timeout(const Duration(seconds: 5));
      await bob
          .start(jid: parseJid('bob@example.com'), password: 'p')
          .timeout(const Duration(seconds: 5));
    });

    tearDown(() async {
      try {
        await alice.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      try {
        await bob.stop(timeout: const Duration(milliseconds: 500));
      } catch (_) {}
      await server.close();
    });

    test('disco advertises pubsub feature', () {
      expect(server.discoFeatures, contains(nsPubsub));
      expect(server.discoFeatures, contains('$nsPubsub#publish'));
    });

    test(
      'publish to a node broadcasts pubsub#event to roster contacts',
      () async {
        final notify = _waitForMsg(
          bob,
          (e) =>
              e.name == 'message' &&
              e.getChild('event', nsPubsubEvent) != null,
        );

        final pub = Element('iq', {'type': 'set', 'id': 'p1'});
        pub
            .c('pubsub', {'xmlns': nsPubsub})
            .c('publish', {'node': _nsTune})
            .c('item', {'id': 'current'})
            .c('tune', {'xmlns': _nsTune})
            .c('title')
            .t('Song');
        final reply = await alice.iqCaller
            .request(pub)
            .timeout(const Duration(seconds: 3));
        expect(reply.attrs['type'], 'result');

        final msg = await notify;
        expect(msg.attrs['from'], 'alice@example.com');
        final event = msg.getChild('event', nsPubsubEvent)!;
        final items = event.getChild('items')!;
        expect(items.attrs['node'], _nsTune);
        final item = items.getChild('item')!;
        expect(item.attrs['id'], 'current');
        expect(item.getChild('tune', _nsTune), isNotNull);
        expect(item.getChild('tune', _nsTune)!.getChildText('title'), 'Song');
      },
    );

    test('items get returns last published item', () async {
      // Publish first.
      final pub = Element('iq', {'type': 'set', 'id': 'p1'});
      pub
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': _nsTune})
          .c('item', {'id': 'current'})
          .c('tune', {'xmlns': _nsTune})
          .c('title')
          .t('Hello');
      await alice.iqCaller
          .request(pub)
          .timeout(const Duration(seconds: 3));

      // Bob (a roster contact) fetches.
      final get = Element('iq', {
        'type': 'get',
        'id': 'g1',
        'to': 'alice@example.com',
      });
      get.c('pubsub', {'xmlns': nsPubsub}).c('items', {'node': _nsTune});
      final reply = await bob.iqCaller
          .request(get)
          .timeout(const Duration(seconds: 3));
      expect(reply.attrs['type'], 'result');
      final items = reply
          .getChild('pubsub', nsPubsub)!
          .getChild('items')!;
      expect(items.attrs['node'], _nsTune);
      final item = items.getChild('item')!;
      expect(item.attrs['id'], 'current');
      expect(item.getChild('tune', _nsTune)!.getChildText('title'), 'Hello');
    });

    test('items get from non-contact is forbidden', () async {
      // First publish something.
      final pub = Element('iq', {'type': 'set', 'id': 'p1'});
      pub
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': _nsTune})
          .c('item', {'id': 'current'})
          .c('tune', {'xmlns': _nsTune});
      await alice.iqCaller
          .request(pub)
          .timeout(const Duration(seconds: 3));

      // Register charlie (not in alice's roster).
      server.userStore.register('charlie', 'p');
      final charlie = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
      );
      addTearDown(
        () => charlie.stop(timeout: const Duration(milliseconds: 500)),
      );
      await charlie
          .start(jid: parseJid('charlie@example.com'), password: 'p')
          .timeout(const Duration(seconds: 5));

      final get = Element('iq', {
        'type': 'get',
        'id': 'g1',
        'to': 'alice@example.com',
      });
      get.c('pubsub', {'xmlns': nsPubsub}).c('items', {'node': _nsTune});
      await expectLater(
        charlie.iqCaller.request(get).timeout(const Duration(seconds: 3)),
        throwsA(isA<Object>()),
      );
    });

    test('retract removes a published item', () async {
      final pub = Element('iq', {'type': 'set', 'id': 'p1'});
      pub
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': _nsTune})
          .c('item', {'id': 'current'})
          .c('tune', {'xmlns': _nsTune});
      await alice.iqCaller
          .request(pub)
          .timeout(const Duration(seconds: 3));

      final retract = Element('iq', {'type': 'set', 'id': 'r1'});
      retract
          .c('pubsub', {'xmlns': nsPubsub})
          .c('retract', {'node': _nsTune})
          .c('item', {'id': 'current'});
      final rep = await alice.iqCaller
          .request(retract)
          .timeout(const Duration(seconds: 3));
      expect(rep.attrs['type'], 'result');

      final get = Element('iq', {
        'type': 'get',
        'id': 'g1',
        'to': 'alice@example.com',
      });
      get.c('pubsub', {'xmlns': nsPubsub}).c('items', {'node': _nsTune});
      final reply = await alice.iqCaller
          .request(get)
          .timeout(const Duration(seconds: 3));
      final items = reply
          .getChild('pubsub', nsPubsub)!
          .getChild('items')!;
      expect(items.getChildren('item'), isEmpty);
    });
  });
}
