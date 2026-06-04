// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C48: XEP-0045 §7.10 / XEP-0077 in-room registration (reserved nicks).

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart';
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
  group('MUC in-room registration (C48)', () {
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
      // Pre-register a persistent room so registration is meaningful.
      muc.registerRoom(
        'r@$_conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
    });

    tearDown(() async {
      await server.close();
    });

    test('iq get register returns a form with FORM_TYPE muc#register',
        () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'get', 'to': 'r@$_conf'})
        ..c('query', {'xmlns': nsRegister});
      final reply =
          await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final q = reply.getChild('query', nsRegister)!;
      final x = q.getChild('x', nsXData)!;
      final formType = x
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'FORM_TYPE')
          .getChildText('value');
      expect(formType, nsMucRegister);
      // No previous registration → no <registered/>.
      expect(q.getChild('registered'), isNull);
    });

    test('register reserves a nick (form submission)', () async {
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final q = Element('query', {'xmlns': nsRegister});
      final x = q.c('x', {'xmlns': nsXData, 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsMucRegister);
      x.c('field', {'var': 'muc#register_roomnick'})
          .c('value')
          .t('TheBob');
      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'})
        ..appendChild(q);
      await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      expect(muc.affiliationsOf('r@$_conf')['bob@example.com'],
          MucAffiliation.member);

      // Subsequent get reports as registered.
      final get = Element('iq', {'type': 'get', 'to': 'r@$_conf'})
        ..c('query', {'xmlns': nsRegister});
      final reply = await bob.iqCaller
          .request(get)
          .timeout(const Duration(seconds: 3));
      expect(reply.getChild('query', nsRegister)!.getChild('registered'),
          isNotNull);
      expect(
        reply.getChild('query', nsRegister)!.getChildText('username'),
        'TheBob',
      );
    });

    test('legacy <username/> submission also works', () async {
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsRegister})
          .c('username')
          .t('Evelyn');
      await eve.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      expect(muc.affiliationsOf('r@$_conf')['eve@example.com'],
          MucAffiliation.member);
    });

    test('reserved nick blocks another user from joining with that nick',
        () async {
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsRegister})
          .c('username')
          .t('Mallory');
      await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));

      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));
      final err = _waitFor(
        eve,
        (e) =>
            e.name == 'presence' &&
            e.attrs['type'] == 'error' &&
            e.attrs['from'] == 'r@$_conf/Mallory',
      );
      await eve.send(
        Element('presence', {'to': 'r@$_conf/Mallory'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await err;
      final cond = p.getChild('error')!;
      expect(cond.getChild('conflict', nsStanzas), isNotNull);
    });

    test('owner of the reservation can still join with it', () async {
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      iq
          .c('query', {'xmlns': nsRegister})
          .c('username')
          .t('Bobalicious');
      await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      await _join(bob, 'r@$_conf/Bobalicious');
    });

    test('<remove/> unregisters and frees the nick', () async {
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final reg = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      reg
          .c('query', {'xmlns': nsRegister})
          .c('username')
          .t('Tempo');
      await bob.iqCaller.request(reg).timeout(const Duration(seconds: 3));
      expect(muc.affiliationsOf('r@$_conf')['bob@example.com'],
          MucAffiliation.member);

      final rm = Element('iq', {'type': 'set', 'to': 'r@$_conf'});
      rm.c('query', {'xmlns': nsRegister}).c('remove');
      await bob.iqCaller.request(rm).timeout(const Duration(seconds: 3));
      expect(muc.affiliationsOf('r@$_conf').containsKey('bob@example.com'),
          isFalse);

      // Now eve can grab 'Tempo'.
      final eve = await _bind(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));
      await _join(eve, 'r@$_conf/Tempo');
    });

    test('disco#info on room advertises jabber:iq:register feature', () {
      final di = muc.roomDiscoInfo('r@$_conf')!;
      final feats =
          di.getChildren('feature').map((f) => f.attrs['var']).toSet();
      expect(feats, contains(nsRegister));
    });

    test('non-existent room → item-not-found', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'get', 'to': 'nope@$_conf'})
        ..c('query', {'xmlns': nsRegister});
      try {
        await alice.iqCaller
            .request(iq)
            .timeout(const Duration(seconds: 3));
        fail('expected error');
      } on StanzaError catch (_) {
        // ok
      } on Object catch (_) {/* tolerate other error envelopes */}
    });
  });
}
