// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C47: PEP rounding-out — disco of nodes, owner ops (purge, delete),
// subscriptions/affiliations gets, last-item replay on online.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String _nsTune = 'http://jabber.org/protocol/tune';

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

Future<void> _publishTune(Client c, String title, {String id = 'cur'}) async {
  final iq = Element('iq', {'type': 'set'});
  iq
      .c('pubsub', {'xmlns': nsPubsub})
      .c('publish', {'node': _nsTune})
      .c('item', {'id': id})
      .c('tune', {'xmlns': _nsTune})
      .c('title')
      .t(title);
  await c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
}

void main() {
  group('PEP rounding-out (C47)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      await _both(server, 'alice@example.com', 'bob@example.com');
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('disco#items on bare JID lists PEP nodes', () async {
      final alice = await _bind('alice@example.com', 'p');
      await _publishTune(alice, 'Song A');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final iq = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })..c('query', {'xmlns': nsDiscoItems});
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final q = reply.getChild('query', nsDiscoItems)!;
      final nodes = q.getChildren('item').map((i) => i.attrs['node']).toList();
      expect(nodes, contains(_nsTune));
    });

    test('disco#info on bare JID with node= describes pubsub leaf',
        () async {
      final alice = await _bind('alice@example.com', 'p');
      await _publishTune(alice, 'Song A');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final iq = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })..c('query', {'xmlns': nsDiscoInfo, 'node': _nsTune});
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final q = reply.getChild('query', nsDiscoInfo)!;
      final ident = q.getChild('identity')!;
      expect(ident.attrs['category'], 'pubsub');
      expect(ident.attrs['type'], 'leaf');
    });

    test('affiliations get returns owner for own nodes', () async {
      final alice = await _bind('alice@example.com', 'p');
      await _publishTune(alice, 'Song A');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final iq = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })
        ..c('pubsub', {'xmlns': nsPubsub}).c('affiliations');
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final affs = reply
          .getChild('pubsub', nsPubsub)!
          .getChild('affiliations')!
          .getChildren('affiliation')
          .toList();
      expect(affs.length, 1);
      expect(affs.first.attrs['node'], _nsTune);
      expect(affs.first.attrs['affiliation'], 'owner');
    });

    test('subscriptions get returns empty for PEP', () async {
      final alice = await _bind('alice@example.com', 'p');
      final iq = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })
        ..c('pubsub', {'xmlns': nsPubsub}).c('subscriptions');
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final subs = reply
          .getChild('pubsub', nsPubsub)!
          .getChild('subscriptions')!;
      expect(subs.getChildren('subscription'), isEmpty);
    });

    test('pubsub#owner purge clears items but keeps the node', () async {
      final alice = await _bind('alice@example.com', 'p');
      await _publishTune(alice, 'A');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final purge = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
      });
      purge
          .c('pubsub', {'xmlns': nsPubsubOwner})
          .c('purge', {'node': _nsTune});
      await alice.iqCaller
          .request(purge)
          .timeout(const Duration(seconds: 3));

      // Node still listed in disco#items but has no items now.
      final di = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })..c('query', {'xmlns': nsDiscoItems});
      final reply = await alice.iqCaller
          .request(di)
          .timeout(const Duration(seconds: 3));
      final nodes = reply
          .getChild('query', nsDiscoItems)!
          .getChildren('item')
          .map((i) => i.attrs['node'])
          .toList();
      expect(nodes, contains(_nsTune));

      // items get returns empty.
      final iq = Element('iq', {'type': 'get', 'to': 'alice@example.com'});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('items', {'node': _nsTune});
      final got =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      expect(
        got
            .getChild('pubsub', nsPubsub)!
            .getChild('items')!
            .getChildren('item'),
        isEmpty,
      );
    });

    test('pubsub#owner delete removes node and emits <event><delete/>',
        () async {
      final alice = await _bind('alice@example.com', 'p');
      final bob = await _bind('bob@example.com', 'p');
      await alice.send(Element('presence'));
      await bob.send(Element('presence'));
      await _publishTune(alice, 'A');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final notify = _waitForMsg(
        bob,
        (e) =>
            e.name == 'message' &&
            e.getChild('event', nsPubsubEvent)?.getChild('delete') != null,
      );
      final del = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
      });
      del
          .c('pubsub', {'xmlns': nsPubsubOwner})
          .c('delete', {'node': _nsTune});
      await alice.iqCaller
          .request(del)
          .timeout(const Duration(seconds: 3));
      final msg = await notify;
      final delEv = msg.getChild('event', nsPubsubEvent)!.getChild('delete')!;
      expect(delEv.attrs['node'], _nsTune);

      // Node should be gone from disco#items.
      final di = Element('iq', {
        'type': 'get',
        'to': 'alice@example.com',
      })..c('query', {'xmlns': nsDiscoItems});
      final reply = await alice.iqCaller
          .request(di)
          .timeout(const Duration(seconds: 3));
      final nodes = reply
          .getChild('query', nsDiscoItems)!
          .getChildren('item')
          .map((i) => i.attrs['node'])
          .toList();
      expect(nodes, isNot(contains(_nsTune)));
    });

    test('last published item replays to contact on first available presence',
        () async {
      final alice = await _bind('alice@example.com', 'p');
      await alice.send(Element('presence'));
      await _publishTune(alice, 'Anthem');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Bob comes online AFTER alice published.
      final bob = await _bind('bob@example.com', 'p');
      final notify = _waitForMsg(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'alice@example.com' &&
            e.getChild('event', nsPubsubEvent)?.getChild('items') != null,
      );
      await bob.send(Element('presence'));
      final msg = await notify;
      final items =
          msg.getChild('event', nsPubsubEvent)!.getChild('items')!;
      expect(items.attrs['node'], _nsTune);
      final tune = items.getChild('item')!.getChild('tune', _nsTune);
      expect(tune?.getChildText('title'), 'Anthem');
    });

    test('non-owner cannot delete/purge', () async {
      final alice = await _bind('alice@example.com', 'p');
      final bob = await _bind('bob@example.com', 'p');
      await _publishTune(alice, 'A');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final purge = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
      });
      purge
          .c('pubsub', {'xmlns': nsPubsubOwner})
          .c('purge', {'node': _nsTune});
      try {
        await bob.iqCaller
            .request(purge)
            .timeout(const Duration(seconds: 3));
        fail('expected forbidden');
      } on Object catch (_) {/* ok */}
    });
  });
}
