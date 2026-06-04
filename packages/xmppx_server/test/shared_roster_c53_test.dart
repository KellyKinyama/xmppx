// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C53: Openfire-style shared roster groups. Members of a shared group
// see each other in their roster with subscription='both' and the
// group's display name as the <group/> tag, without explicit subscribe.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('shared roster groups (C53)', () {
    late Server server;
    late SharedRosterStore shared;

    setUp(() async {
      shared = SharedRosterStore.inMemory();
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory(
          {'alice': 's', 'bob': 's', 'carol': 's'},
        ),
        sharedRoster: shared,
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

    Future<Element> rosterGet(Client c) async {
      final iq = Element('iq', {'type': 'get'})
        ..c('query', {'xmlns': nsRoster});
      return c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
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
        if (v != null && !completer.isCompleted) {
          completer.complete(v);
        }
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    test('members see each other in roster get with sub=both + group tag',
        () async {
      shared.setDisplayName('staff', 'Staff');
      shared.addMember('staff', 'alice@example.com');
      shared.addMember('staff', 'bob@example.com');
      final alice = await bind('alice@example.com', 's');

      final res = await rosterGet(alice);
      final items = res.getChild('query', nsRoster)!.getChildren('item');
      expect(items.length, 1);
      final bob = items.first;
      expect(bob.attrs['jid'], 'bob@example.com');
      expect(bob.attrs['subscription'], 'both');
      final groups = bob.getChildren('group').map((g) => g.text).toList();
      expect(groups, ['Staff']);
    });

    test('no shared groups → roster get is empty', () async {
      final alice = await bind('alice@example.com', 's');
      final res = await rosterGet(alice);
      final items = res.getChild('query', nsRoster)!.getChildren('item');
      expect(items, isEmpty);
    });

    test('addMember after recipient is online pushes a roster set', () async {
      shared.addMember('team', 'alice@example.com');
      final alice = await bind('alice@example.com', 's');
      // Initial available presence so we are a fully online resource.
      await alice.send(Element('presence'));

      final pushFuture = waitFor<Element>(alice, (s) {
        if (s.name != 'iq' || s.attrs['type'] != 'set') return null;
        final q = s.getChild('query', nsRoster);
        if (q == null) return null;
        return s;
      });
      shared.addMember('team', 'bob@example.com');
      final push = await pushFuture;
      final q = push.getChild('query', nsRoster)!;
      final jids =
          q.getChildren('item').map((i) => i.attrs['jid']).toList();
      expect(jids, contains('bob@example.com'));
    });

    test('shared peers receive each other\'s presence without subscribe',
        () async {
      shared.addMember('team', 'alice@example.com');
      shared.addMember('team', 'bob@example.com');
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'presence') return null;
        if ((s.attrs['type'] ?? '') != '') return null;
        final from = s.attrs['from'] ?? '';
        if (!from.startsWith('alice@example.com')) return null;
        return s;
      });
      // Bob sends initial presence first so server has a live session
      // to broadcast to.
      await bob.send(Element('presence'));
      await alice.send(Element('presence'));
      await got;
    });

    test('removeMember drops the entry from subsequent roster get', () async {
      shared.addMember('team', 'alice@example.com');
      shared.addMember('team', 'bob@example.com');
      shared.addMember('team', 'carol@example.com');
      final alice = await bind('alice@example.com', 's');

      var res = await rosterGet(alice);
      var jids = res
          .getChild('query', nsRoster)!
          .getChildren('item')
          .map((i) => i.attrs['jid'])
          .toList();
      expect(jids.toSet(), {'bob@example.com', 'carol@example.com'});

      shared.removeMember('team', 'bob@example.com');
      res = await rosterGet(alice);
      jids = res
          .getChild('query', nsRoster)!
          .getChildren('item')
          .map((i) => i.attrs['jid'])
          .toList();
      expect(jids, ['carol@example.com']);
    });
  });
}
