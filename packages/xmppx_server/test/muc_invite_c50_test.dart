// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C50: XEP-0045 §7.8 mediated MUC invitations and declines.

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

Future<void> _join(Client c, String roomNickJid) async {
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
  await ready;
}

void main() {
  group('MUC mediated invitations (C50)', () {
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

    test('mediated invite reaches the invitee with both x payloads',
        () async {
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

      final got = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'r@$_conf' &&
            e.getChild('x', nsMucUser)?.getChild('invite') != null,
      );

      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'})
          .c('reason')
          .t('come hang out');
      await alice.send(m);

      final inv = await got;
      final mucX = inv.getChild('x', nsMucUser)!;
      final inviteEl = mucX.getChild('invite')!;
      expect(inviteEl.attrs['from'], 'alice@example.com');
      expect(inviteEl.getChildText('reason'), 'come hang out');
      // XEP-0249 hint.
      final hint = inv.getChild('x', 'jabber:x:conference')!;
      expect(hint.attrs['jid'], 'r@$_conf');
      expect(hint.attrs['reason'], 'come hang out');
      // Body summary.
      expect(inv.getChildText('body'), contains('r@$_conf'));
    });

    test('members-only invite auto-adds invitee as member', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, membersOnly: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');

      final got = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.getChild('x', nsMucUser)?.getChild('invite') != null,
      );
      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'});
      await alice.send(m);
      await got;

      expect(muc.affiliationsOf('r@$_conf')['bob@example.com'], 'member');
      // Bob can now actually join the members-only room.
      await _join(bob, 'r@$_conf/Bob');
    });

    test('members-only: non-admin inviter is forbidden', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, membersOnly: true),
        affiliations: {
          'alice@example.com': 'owner',
          'bob@example.com': 'member',
        },
      );
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await _join(bob, 'r@$_conf/Bob');

      final bounce = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            e.getChild('error')?.getChild('forbidden', nsStanzas) != null,
      );
      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'eve@example.com'});
      await bob.send(m);
      await bounce;
      expect(
          muc.affiliationsOf('r@$_conf').containsKey('eve@example.com'),
          isFalse);
    });

    test('invite includes <password/> on protected rooms', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true, password: 'sesame'),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final joined = _waitFor(
        alice,
        (e) =>
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$_conf/Alice' &&
            e.getChild('x', nsMucUser) != null,
      );
      final pres = Element('presence', {'to': 'r@$_conf/Alice'});
      pres.c('x', {'xmlns': nsMuc}).c('password').t('sesame');
      await alice.send(pres);
      await joined;

      final got = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.getChild('x', nsMucUser)?.getChild('invite') != null,
      );
      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'});
      await alice.send(m);
      final inv = await got;
      expect(inv.getChild('x', nsMucUser)!.getChildText('password'),
          'sesame');
      expect(inv.getChild('x', 'jabber:x:conference')!.attrs['password'],
          'sesame');
    });

    test('decline is forwarded to original inviter', () async {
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

      final dec = _waitFor(
        alice,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'r@$_conf' &&
            e.getChild('x', nsMucUser)?.getChild('decline') != null,
      );
      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('decline', {'to': 'alice@example.com'})
          .c('reason')
          .t('busy');
      await bob.send(m);
      final reply = await dec;
      final decEl = reply.getChild('x', nsMucUser)!.getChild('decline')!;
      expect(decEl.attrs['from'], 'bob@example.com');
      expect(decEl.getChildText('reason'), 'busy');
    });

    test('non-occupant cannot invite', () async {
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      // Alice is NOT joining.
      final bounce = _waitFor(
        alice,
        (e) =>
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            e.getChild('error')?.getChild('not-acceptable', nsStanzas) !=
                null,
      );
      final m = Element('message', {'to': 'r@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'});
      await alice.send(m);
      await bounce;
    });

    test('invite to unknown room → item-not-found', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bounce = _waitFor(
        alice,
        (e) =>
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            e.getChild('error')?.getChild('item-not-found', nsStanzas) !=
                null,
      );
      final m = Element('message', {'to': 'nope@$_conf'});
      m
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'});
      await alice.send(m);
      await bounce;
    });
  });
}
