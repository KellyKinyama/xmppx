// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C42 MUC additions: room config, password gating,
// members-only gating, kick, ban, subject, history, destroy.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

Future<Element> _firstStanza(
  Client c,
  bool Function(Element) test, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final got = Completer<Element>();
  c.events.on('stanza', (Object? e, [Object? _]) {
    if (e is Element && test(e) && !got.isCompleted) {
      got.complete(e);
    }
  });
  return got.future.timeout(timeout);
}

Future<Client> _bindUser(
  Server server,
  String jid,
  String pw,
) async {
  final c = await Client.tcp(host: '127.0.0.1', port: server.port);
  await c
      .start(jid: parseJid(jid), password: pw)
      .timeout(const Duration(seconds: 5));
  return c;
}

void main() {
  group('xmppx_server MUC C42 (config / kick / ban / subject / history)', () {
    late Server server;
    late MucService muc;
    const conf = 'conference.example.com';

    setUp(() async {
      muc = MucService(host: conf);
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

    test('first joiner becomes owner; presence carries affiliation=owner',
        () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));

      final selfPres = _firstStanza(alice, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'r1@$conf/Alice' &&
            e.getChild('x', nsMucUser) != null;
      });
      await alice.send(
        Element('presence', {'to': 'r1@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await selfPres;
      final item = p.getChild('x', nsMucUser)!.getChild('item')!;
      expect(item.attrs['affiliation'], 'owner');
      expect(item.attrs['role'], 'moderator');
      // 201 = room newly created
      final codes = p
          .getChild('x', nsMucUser)!
          .getChildren('status')
          .map((s) => s.attrs['code'])
          .toSet();
      expect(codes, containsAll(['110', '201']));
      expect(muc.affiliationsOf('r1@$conf')['alice@example.com'], 'owner');
    });

    test('password-protected room rejects join without password', () async {
      muc.registerRoom(
        'pw@$conf',
        config: MucRoomConfig(password: 'sekret', persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );

      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      final err = _firstStanza(bob, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'pw@$conf/Bob' &&
            e.attrs['type'] == 'error';
      });
      await bob.send(
        Element('presence', {'to': 'pw@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      final p = await err;
      expect(p.getChild('error')!.getChild('not-authorized'), isNotNull);
    });

    test('password-protected room accepts join with correct password',
        () async {
      muc.registerRoom(
        'pw2@$conf',
        config: MucRoomConfig(password: 'sekret', persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );

      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      final ok = _firstStanza(bob, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'pw2@$conf/Bob' &&
            e.attrs['type'] == null &&
            (e.getChild('x', nsMucUser)
                    ?.getChildren('status')
                    .any((s) => s.attrs['code'] == '110') ??
                false);
      });
      final p = Element('presence', {'to': 'pw2@$conf/Bob'});
      p.c('x', {'xmlns': nsMuc}).c('password').t('sekret');
      await bob.send(p);
      await ok;
    });

    test('members-only room rejects non-members', () async {
      muc.registerRoom(
        'club@$conf',
        config: MucRoomConfig(membersOnly: true, persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );

      final eve = await _bindUser(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));

      final err = _firstStanza(eve, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'club@$conf/Eve' &&
            e.attrs['type'] == 'error';
      });
      await eve.send(
        Element('presence', {'to': 'club@$conf/Eve'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await err;
      expect(
        p.getChild('error')!.getChild('registration-required'),
        isNotNull,
      );
    });

    test('owner can fetch and submit muc#owner config form', () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice.send(
        Element('presence', {'to': 'cfg@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Fetch config form.
      final getReply = await alice.iqCaller.request(
        Element('iq', {'type': 'get', 'to': 'cfg@$conf'})
          ..c('query', {'xmlns': nsMucOwner}),
      );
      expect(getReply.attrs['type'], 'result');
      final form =
          getReply.getChild('query', nsMucOwner)!.getChild('x', nsXData)!;
      expect(form.attrs['type'], 'form');
      // FORM_TYPE present.
      final formType = form
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'FORM_TYPE')
          .getChildText('value');
      expect(formType, nsMucRoomconfig);

      // Submit a new name + make persistent.
      final submit = Element('iq', {'type': 'set', 'to': 'cfg@$conf'});
      final q = submit.c('query', {'xmlns': nsMucOwner});
      final x = q.c('x', {'xmlns': nsXData, 'type': 'submit'});
      void setField(String name, String value) {
        x.c('field', {'var': name}).c('value').t(value);
      }

      setField('FORM_TYPE', nsMucRoomconfig);
      setField('muc#roomconfig_roomname', 'My Lobby');
      setField('muc#roomconfig_persistentroom', '1');

      final setReply = await alice.iqCaller.request(submit);
      expect(setReply.attrs['type'], 'result');

      expect(muc.affiliationsOf('cfg@$conf')['alice@example.com'], 'owner');
      // Verify via disco#info.
      final disco = muc.roomDiscoInfo('cfg@$conf')!;
      final nameField = disco
          .getChild('x', nsXData)!
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'muc#roomconfig_roomname')
          .getChildText('value');
      expect(nameField, 'My Lobby');
    });

    test('non-owner gets forbidden on muc#owner set', () async {
      muc.registerRoom(
        'locked@$conf',
        config: MucRoomConfig(persistent: true),
        affiliations: {'alice@example.com': 'owner'},
      );
      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      final iq = Element('iq', {'type': 'get', 'to': 'locked@$conf'})
        ..c('query', {'xmlns': nsMucOwner});
      await expectLater(bob.iqCaller.request(iq), throwsA(anything));
    });

    test('owner can kick (role=none) via muc#admin', () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await alice.send(
        Element('presence', {'to': 'kick@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await bob.send(
        Element('presence', {'to': 'kick@$conf/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final bobKicked = _firstStanza(bob, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'kick@$conf/Bob' &&
            e.attrs['type'] == 'unavailable' &&
            (e
                    .getChild('x', nsMucUser)
                    ?.getChildren('status')
                    .any((s) => s.attrs['code'] == '307') ??
                false);
      });

      final kick = Element('iq', {'type': 'set', 'to': 'kick@$conf'});
      kick.c('query', {'xmlns': nsMucAdmin}).c('item', {
        'nick': 'Bob',
        'role': 'none',
      });
      final r = await alice.iqCaller.request(kick);
      expect(r.attrs['type'], 'result');
      await bobKicked;
    });

    test('owner can ban (affiliation=outcast); banned user cannot rejoin',
        () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final eve = await _bindUser(server, 'eve@example.com', 's');
      addTearDown(() => eve.stop(timeout: const Duration(milliseconds: 500)));

      await alice.send(
        Element('presence', {'to': 'ban@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await eve.send(
        Element('presence', {'to': 'ban@$conf/Eve'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final ban = Element('iq', {'type': 'set', 'to': 'ban@$conf'});
      ban.c('query', {'xmlns': nsMucAdmin}).c('item', {
        'jid': 'eve@example.com',
        'affiliation': 'outcast',
      });
      await alice.iqCaller.request(ban);

      // Eve should now be unable to rejoin.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final err = _firstStanza(eve, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'ban@$conf/Eve' &&
            e.attrs['type'] == 'error';
      });
      await eve.send(
        Element('presence', {'to': 'ban@$conf/Eve'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await err;
      expect(p.getChild('error')!.getChild('forbidden'), isNotNull);
    });

    test('subject change broadcasts <subject> and is delivered on later join',
        () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice.send(
        Element('presence', {'to': 'topic@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final aliceSeesSubject = _firstStanza(alice, (e) {
        return e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChild('subject') != null;
      });
      final setSubject = Element('message', {
        'to': 'topic@$conf',
        'type': 'groupchat',
      });
      setSubject.c('subject').t('about the topic');
      await alice.send(setSubject);
      await aliceSeesSubject;

      // Bob joins later, should get the subject.
      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final bobSubject = _firstStanza(bob, (e) {
        return e.name == 'message' &&
            e.getChild('subject') != null;
      });
      await bob.send(
        Element('presence', {'to': 'topic@$conf/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final s = await bobSubject;
      expect(s.getChild('subject')!.children.whereType<String>().join(),
          'about the topic');
    });

    test('history is replayed on join with <delay>', () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice.send(
        Element('presence', {'to': 'hist@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      for (final body in ['msg1', 'msg2', 'msg3']) {
        final m = Element('message', {'to': 'hist@$conf', 'type': 'groupchat'});
        m.c('body').t(body);
        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      final replays = <String>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChild('delay', nsOfflineDelay) != null) {
          final b = e.getChildText('body');
          if (b != null) replays.add(b);
        }
      });
      await bob.send(
        Element('presence', {'to': 'hist@$conf/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(replays, ['msg1', 'msg2', 'msg3']);
    });

    test('owner destroys room → all occupants get <destroy>', () async {
      final alice = await _bindUser(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      final bob = await _bindUser(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      await alice.send(
        Element('presence', {'to': 'doom@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await bob.send(
        Element('presence', {'to': 'doom@$conf/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final bobDestroyed = _firstStanza(bob, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'doom@$conf/Bob' &&
            e.attrs['type'] == 'unavailable' &&
            (e.getChild('x', nsMucUser)?.getChild('destroy') != null);
      });

      final destroy = Element('iq', {'type': 'set', 'to': 'doom@$conf'});
      destroy.c('query', {'xmlns': nsMucOwner}).c('destroy').c('reason').t(
        'time to go',
      );
      final r = await alice.iqCaller.request(destroy);
      expect(r.attrs['type'], 'result');
      final p = await bobDestroyed;
      final dEl = p.getChild('x', nsMucUser)!.getChild('destroy')!;
      expect(dEl.getChildText('reason'), 'time to go');
      expect(muc.roomCount, 0);
    });
  });
}
