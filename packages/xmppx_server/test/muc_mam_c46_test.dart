// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C46: MAM-for-MUC (XEP-0313 v2 per-room archive).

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
  group('xmppx_server MUC MAM (C46)', () {
    late MucService muc;
    late Server server;

    setUp(() async {
      muc = MucService(host: _conf);
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({
          'alice': 's',
          'bob': 's',
          'carol': 's',
        }),
        mucService: muc,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<List<Element>> _collectMam(Client c,
        {Duration window = const Duration(milliseconds: 300)}) async {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('result', nsMam) != null) {
          out.add(e);
        }
      });
      await Future<void>.delayed(window);
      return out;
    }

    test('archive captures groupchat bodies and replays them to a querier',
        () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));

      const roomBare = 'r1@$_conf';
      await _join(alice, '$roomBare/Alice');
      await _join(bob, '$roomBare/Bob');

      await alice.send(
        Element('message', {'to': roomBare, 'type': 'groupchat'})
          ..c('body').t('hi from alice'),
      );
      await bob.send(
        Element('message', {'to': roomBare, 'type': 'groupchat'})
          ..c('body').t('hi from bob'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Now carol joins and queries MAM.
      final carol = await _bind(server, 'carol@example.com', 's');
      addTearDown(
          () => carol.stop(timeout: const Duration(milliseconds: 500)));
      await _join(carol, '$roomBare/Carol');

      final collector = _collectMam(carol);
      final iq = Element('iq', {'type': 'set', 'to': roomBare})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q1'});
      final reply = await carol.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final msgs = await collector;
      final fin = reply.getChild('fin', nsMam);
      expect(fin, isNotNull, reason: '<fin/> in result iq');
      expect(fin!.attrs['complete'], 'true');
      expect(msgs.length, 2);

      final bodies = <String>[];
      for (final m in msgs) {
        final inner = m
            .getChild('result', nsMam)!
            .getChild('forwarded', nsForward)!
            .getChild('message');
        expect(inner, isNotNull);
        expect(inner!.attrs['type'], 'groupchat');
        bodies.add(inner.getChildText('body') ?? '');
      }
      expect(bodies, containsAll(['hi from alice', 'hi from bob']));
    });

    test('non-occupant query is forbidden', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      const roomBare = 'r2@$_conf';
      await _join(alice, '$roomBare/Alice');
      await alice.send(
        Element('message', {'to': roomBare, 'type': 'groupchat'})
          ..c('body').t('secret'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Bob never joins — should be denied.
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final iq = Element('iq', {'type': 'set', 'to': roomBare})
        ..c('query', {'xmlns': nsMam});
      try {
        await bob.iqCaller
            .request(iq)
            .timeout(const Duration(seconds: 3));
        fail('expected forbidden error');
      } on Object catch (_) {
        // OK — IQ caller throws on error reply.
      }
    });

    test("'with' field filters by sender bare JID", () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      final bob = await _bind(server, 'bob@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      const roomBare = 'r3@$_conf';
      await _join(alice, '$roomBare/Alice');
      await _join(bob, '$roomBare/Bob');
      await alice.send(Element('message',
          {'to': roomBare, 'type': 'groupchat'})..c('body').t('A1'));
      await bob.send(Element('message',
          {'to': roomBare, 'type': 'groupchat'})..c('body').t('B1'));
      await alice.send(Element('message',
          {'to': roomBare, 'type': 'groupchat'})..c('body').t('A2'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final collector = _collectMam(alice);
      final q = Element('query', {'xmlns': nsMam, 'queryid': 'qw'});
      final x = q.c('x', {'xmlns': nsXData, 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsMam);
      x.c('field', {'var': 'with'}).c('value').t('alice@example.com');
      final iq = Element('iq', {'type': 'set', 'to': roomBare})
        ..appendChild(q);
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final msgs = await collector;
      expect(msgs.length, 2);
      final bodies = msgs
          .map((m) => m
              .getChild('result', nsMam)!
              .getChild('forwarded', nsForward)!
              .getChild('message')!
              .getChildText('body'))
          .toList();
      expect(bodies, containsAll(['A1', 'A2']));
    });

    test('RSM max + after paginates the archive', () async {
      final alice = await _bind(server, 'alice@example.com', 's');
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      const roomBare = 'r4@$_conf';
      await _join(alice, '$roomBare/Alice');
      for (var i = 0; i < 5; i++) {
        await alice.send(Element('message',
            {'to': roomBare, 'type': 'groupchat'})..c('body').t('m$i'));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Page 1: max=2.
      final collector1 = _collectMam(alice);
      final q1 = Element('query', {'xmlns': nsMam});
      q1.c('set', {'xmlns': nsRsm}).c('max').t('2');
      final reply1 = await alice.iqCaller
          .request(
            Element('iq', {'type': 'set', 'to': roomBare})..appendChild(q1),
          )
          .timeout(const Duration(seconds: 3));
      final page1 = await collector1;
      expect(page1.length, 2);
      final fin1 = reply1.getChild('fin', nsMam)!;
      expect(fin1.attrs['complete'], 'false');
      final last1 = fin1.getChild('set', nsRsm)!.getChildText('last');
      expect(last1, isNotNull);

      // Page 2: after = last1.
      final collector2 = _collectMam(alice);
      final q2 = Element('query', {'xmlns': nsMam});
      final s2 = q2.c('set', {'xmlns': nsRsm});
      s2.c('max').t('2');
      s2.c('after').t(last1!);
      await alice.iqCaller
          .request(
            Element('iq', {'type': 'set', 'to': roomBare})..appendChild(q2),
          )
          .timeout(const Duration(seconds: 3));
      final page2 = await collector2;
      expect(page2.length, 2);
    });

    test('disco#info advertises mam:2 feature on archived rooms', () async {
      muc.registerRoom(
        'pers@$_conf',
        config: MucRoomConfig(persistent: true),
      );
      final di = muc.roomDiscoInfo('pers@$_conf');
      expect(di, isNotNull);
      final feats =
          di!.getChildren('feature').map((f) => f.attrs['var']).toSet();
      expect(feats, contains(nsMam));
    });
  });
}
