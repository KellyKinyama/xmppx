// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C58: XEP-0421 anonymous unique occupant identifiers audit. The MUC
// service stamps a per-room <occupant-id/> on every presence and
// groupchat / PM message it relays, the id is STABLE across a
// rejoin (same real bare JID), DIFFERS across rooms, and the room's
// disco#info advertises urn:xmpp:occupant-id:0 as a feature.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0421 occupant-id (C58)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: 'conf.example.com'),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<T> waitFor<T>(
      Client c,
      T? Function(Element s) match, {
      Duration timeout = const Duration(seconds: 3),
    }) {
      final completer = Completer<T>();
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is! Element) return;
        final v = match(e);
        if (v != null && !completer.isCompleted) completer.complete(v);
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    Future<Element> join(Client c, String roomFull) async {
      final p = Element('presence', {'to': roomFull});
      p.c('x', {'xmlns': nsMuc});
      final self = waitFor<Element>(c, (s) {
        if (s.name != 'presence') return null;
        final from = s.attrs['from'] ?? '';
        if (from != roomFull) return null;
        // self-presence is marked by <status code='110'/>
        final x = s.getChild('x', nsMucUser);
        if (x == null) return null;
        final codes = x.getChildren('status').map((c) => c.attrs['code']);
        if (!codes.contains('110')) return null;
        return s;
      });
      await c.send(p);
      return self;
    }

    Future<void> leave(Client c, String roomFull) async {
      await c.send(
        Element('presence', {'to': roomFull, 'type': 'unavailable'}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    test('self-presence on join carries <occupant-id/>', () async {
      final alice = await bind('alice@example.com', 's');
      final self = await join(alice, 'r1@conf.example.com/Alice');
      final oc = self.getChild('occupant-id', nsOccupantId);
      expect(oc, isNotNull);
      expect(oc!.attrs['id'], isNotEmpty);
    });

    test('groupchat broadcast carries the sender\'s occupant-id', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      final aliceSelf = await join(alice, 'r1@conf.example.com/Alice');
      await join(bob, 'r1@conf.example.com/Bob');

      final aliceOc =
          aliceSelf.getChild('occupant-id', nsOccupantId)!.attrs['id']!;

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.attrs['type'] != 'groupchat') return null;
        if (s.getChildText('body') != 'hello') return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'r1@conf.example.com', 'type': 'groupchat'},
      );
      m.c('body').t('hello');
      await alice.send(m);
      final delivered = await got;
      expect(
        delivered.getChild('occupant-id', nsOccupantId)!.attrs['id'],
        aliceOc,
      );
    });

    test('occupant-id is STABLE across leave + rejoin under a new nick',
        () async {
      final alice = await bind('alice@example.com', 's');
      final first =
          await join(alice, 'r1@conf.example.com/Alice');
      final firstId =
          first.getChild('occupant-id', nsOccupantId)!.attrs['id']!;

      await leave(alice, 'r1@conf.example.com/Alice');

      final second =
          await join(alice, 'r1@conf.example.com/Alicia');
      final secondId =
          second.getChild('occupant-id', nsOccupantId)!.attrs['id']!;

      expect(secondId, firstId);
    });

    test('occupant-id DIFFERS across rooms for same user', () async {
      final alice = await bind('alice@example.com', 's');
      final r1 = await join(alice, 'r1@conf.example.com/Alice');
      final r2 = await join(alice, 'r2@conf.example.com/Alice');
      final id1 = r1.getChild('occupant-id', nsOccupantId)!.attrs['id']!;
      final id2 = r2.getChild('occupant-id', nsOccupantId)!.attrs['id']!;
      expect(id1, isNot(equals(id2)));
    });

    test('disco#info on a room advertises urn:xmpp:occupant-id:0', () async {
      final alice = await bind('alice@example.com', 's');
      await join(alice, 'r1@conf.example.com/Alice');

      final iq = Element('iq', {
        'type': 'get',
        'to': 'r1@conf.example.com',
      })
        ..c('query', {'xmlns': nsDiscoInfo});
      final res =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final feats = res
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .toList();
      expect(feats, contains(nsOccupantId));
    });

    test('history replay carries <occupant-id/> on each replayed message',
        () async {
      final alice = await bind('alice@example.com', 's');
      final aliceSelf =
          await join(alice, 'r1@conf.example.com/Alice');
      final aliceOc =
          aliceSelf.getChild('occupant-id', nsOccupantId)!.attrs['id']!;

      final m = Element(
        'message',
        {'to': 'r1@conf.example.com', 'type': 'groupchat'},
      );
      m.c('body').t('past msg');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bob = await bind('bob@example.com', 's');
      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.attrs['type'] != 'groupchat') return null;
        if (s.getChildText('body') != 'past msg') return null;
        return s;
      });
      await join(bob, 'r1@conf.example.com/Bob');
      final replayed = await got;
      expect(
        replayed.getChild('occupant-id', nsOccupantId)!.attrs['id'],
        aliceOc,
      );
    });
  });
}
