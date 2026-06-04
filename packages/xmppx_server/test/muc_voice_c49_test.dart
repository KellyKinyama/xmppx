// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C49: XEP-0045 §8.6 / §8.9 voice and moderator management.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _conf = 'conference.example.com';

Future<Client> _bind(Server s, String jid, String pw) async {
  final c = await Client.tcp(host: '127.0.0.1', port: s.port);
  await c
      .start(jid: parseJid(jid), password: pw)
      .timeout(const Duration(seconds: 5));
  return c;
}

Future<Element> _waitFor(
  Client c,
  bool Function(Element) test, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final got = Completer<Element>();
  c.events.on('stanza', (Object? e, [Object? _]) {
    if (e is Element && test(e) && !got.isCompleted) got.complete(e);
  });
  return got.future.timeout(timeout);
}

Future<Element> _join(Client c, String roomNickJid) async {
  final ready = _waitFor(
    c,
    (e) =>
        e.name == 'presence' &&
        e.attrs['from'] == roomNickJid &&
        e.getChild('x', nsMucUser) != null,
  );
  await c.send(
    Element('presence', {'to': roomNickJid})..c('x', {'xmlns': nsMuc}),
  );
  return ready;
}

void main() {
  group('MUC voice + moderator management (C49)', () {
    late MucService muc;
    late Server server;

    setUp(() async {
      muc = MucService(host: _conf);
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({
          'alice': 's',
          'bob': 's',
          'eve': 's',
        }),
        mucService: muc,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('moderated room: non-admin joins as visitor', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, moderated: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');

      expect(muc.roleOfNick('r@$_conf', 'Alice'), 'moderator');
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'visitor');
    });

    test('moderator grants voice (visitor → participant)', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, moderated: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'visitor');

      final updated = _waitFor(
        bob,
        (e) =>
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$_conf/Bob' &&
            (e.getChild('x', nsMucUser)?.getChild('item')?.attrs['role']) ==
                'participant',
      );
      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'nick': 'Bob', 'role': 'participant'});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      await updated;
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'participant');
    });

    test('moderator revokes voice (participant → visitor)', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'participant');

      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'nick': 'Bob', 'role': 'visitor'});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'visitor');
    });

    test('non-moderator cannot change roles', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');
      await _join(eve, 'r@$_conf/Eve');

      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'nick': 'Eve', 'role': 'visitor'});
      bool threw = false;
      try {
        await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      } on Object catch (_) {
        threw = true;
      }
      expect(threw, isTrue);
      expect(muc.roleOfNick('r@$_conf', 'Eve'), 'participant');
    });

    test('owner grants moderator role (participant → moderator)', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');

      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'nick': 'Bob', 'role': 'moderator'});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'moderator');
    });

    test('non-owner moderator cannot grant moderator role', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {
          'alice@example.com': 'owner',
          'bob@example.com': 'admin',
        },
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');
      await _join(eve, 'r@$_conf/Eve');
      expect(muc.roleOfNick('r@$_conf', 'Bob'), 'moderator');

      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'nick': 'Eve', 'role': 'moderator'});
      bool threw = false;
      try {
        await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      } on Object catch (_) {
        threw = true;
      }
      expect(threw, isTrue);
      expect(muc.roleOfNick('r@$_conf', 'Eve'), 'participant');
    });

    test('voice list query: get items with role=visitor', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, moderated: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');
      await _join(eve, 'r@$_conf/Eve');

      final iq = Element('iq', {'type': 'get', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'role': 'visitor'});
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final items =
          reply.getChild('query', nsMucAdmin)!.getChildren('item').toList();
      final nicks = items.map((i) => i.attrs['nick']).toSet();
      expect(nicks, {'Bob', 'Eve'});
    });

    test('moderator list query: get items with role=moderator', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {
          'alice@example.com': 'owner',
          'bob@example.com': 'admin',
        },
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');

      final iq = Element('iq', {'type': 'get', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsMucAdmin})
          .c('item', {'role': 'moderator'});
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final items =
          reply.getChild('query', nsMucAdmin)!.getChildren('item').toList();
      final nicks = items.map((i) => i.attrs['nick']).toSet();
      expect(nicks, {'Alice', 'Bob'});
    });

    test('disco#info advertises muc_moderated', () {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, moderated: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final di = muc.roomDiscoInfo('r@$_conf')!;
      final feats =
          di.getChildren('feature').map((f) => f.attrs['var']).toSet();
      expect(feats, contains('muc_moderated'));
    });
  });
}
