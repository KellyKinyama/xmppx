// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C51: XEP-0045 §7.5 MUC private messages.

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
  group('MUC private messages (C51)', () {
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
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
    });

    tearDown(() async {
      await server.close();
    });

    test('PM from one occupant to another rewrites from and tags muc#user',
        () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');

      final got = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'r@$_conf/Alice' &&
            e.getChildText('body') == 'psst',
      );
      final m = Element('message', {
        'to': 'r@$_conf/Bob',
        'type': 'chat',
      });
      m.c('body').t('psst');
      await alice.send(m);
      final pm = await got;
      expect(pm.attrs['type'], 'chat');
      expect(pm.getChild('x', nsMucUser), isNotNull);
      expect(pm.getChild('occupant-id', nsOccupantId), isNotNull);
    });

    test('non-occupant sender → not-acceptable', () async {
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));
      final bounce = _waitFor(
        eve,
        (e) =>
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            e.getChild('error')?.getChild('not-acceptable', nsStanzas) !=
                null,
      );
      final m = Element('message', {
        'to': 'r@$_conf/Bob',
        'type': 'chat',
      });
      m.c('body').t('hi');
      await eve.send(m);
      await bounce;
    });

    test('unknown nick → item-not-found', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await _join(alice, 'r@$_conf/Alice');
      final bounce = _waitFor(
        alice,
        (e) =>
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            e.getChild('error')?.getChild('item-not-found', nsStanzas) !=
                null,
      );
      final m = Element('message', {
        'to': 'r@$_conf/Ghost',
        'type': 'chat',
      });
      m.c('body').t('hi');
      await alice.send(m);
      await bounce;
    });

    test('chat states (typing) pass through as PM', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await _join(alice, 'r@$_conf/Alice');
      await _join(bob, 'r@$_conf/Bob');

      final got = _waitFor(
        bob,
        (e) =>
            e.name == 'message' &&
            e.attrs['from'] == 'r@$_conf/Alice' &&
            e.getChild('composing', 'http://jabber.org/protocol/chatstates') !=
                null,
      );
      final m = Element('message', {
        'to': 'r@$_conf/Bob',
        'type': 'chat',
      });
      m.c('composing', {'xmlns': 'http://jabber.org/protocol/chatstates'});
      await alice.send(m);
      final pm = await got;
      expect(pm.getChild('x', nsMucUser), isNotNull);
    });
  });
}
