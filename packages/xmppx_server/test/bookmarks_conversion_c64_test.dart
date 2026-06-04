// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C64: XEP-0411 bookmarks conversion. Legacy <storage xmlns=
// 'storage:bookmarks'> sets via XEP-0049 private XML are mirrored into
// the modern PEP urn:xmpp:bookmarks:1 node, and legacy gets are
// synthesized from the PEP node so XEP-0048 and XEP-0402 clients see
// the same conference list.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const nsPriv = 'jabber:iq:private';
const nsBm1 = 'storage:bookmarks';
const nsBm2 = 'urn:xmpp:bookmarks:1';
const nsPubsub = 'http://jabber.org/protocol/pubsub';

void main() {
  group('XEP-0411 bookmarks conversion (C64)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> bind(String jid, String pw, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Element privateSet(Element child) {
      final iq = Element('iq', {'type': 'set', 'id': 's'});
      iq.c('query', {'xmlns': nsPriv}).appendChild(child);
      return iq;
    }

    Element privateGetStorage() {
      final iq = Element('iq', {'type': 'get', 'id': 'g'});
      iq
          .c('query', {'xmlns': nsPriv})
          .c('storage', {'xmlns': nsBm1});
      return iq;
    }

    Element legacyStorage(List<Map<String, String>> rooms) {
      final s = Element('storage', {'xmlns': nsBm1});
      for (final r in rooms) {
        final c = Element('conference', {
          'jid': r['jid']!,
          if (r['name'] != null) 'name': r['name']!,
          if (r['autojoin'] != null) 'autojoin': r['autojoin']!,
        });
        if (r['nick'] != null) c.c('nick').t(r['nick']!);
        s.appendChild(c);
      }
      return s;
    }

    test('legacy set mirrors into PEP bookmarks:1', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      await c.iqCaller.request(privateSet(legacyStorage([
        {
          'jid': 'r1@chat.example.com',
          'name': 'Room One',
          'autojoin': 'true',
          'nick': 'A',
        },
        {'jid': 'r2@chat.example.com', 'name': 'Room Two'},
      ])));

      final bm = server.bookmarks2('alice@example.com');
      expect(bm.keys.toSet(), {'r1@chat.example.com', 'r2@chat.example.com'});
      expect(bm['r1@chat.example.com']!.attrs['name'], 'Room One');
      expect(bm['r1@chat.example.com']!.attrs['autojoin'], 'true');
      expect(bm['r1@chat.example.com']!.getChildText('nick'), 'A');
      expect(bm['r2@chat.example.com']!.attrs['name'], 'Room Two');
    });

    test('legacy get synthesizes <storage/> from PEP', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      // Publish directly to PEP bookmarks:1.
      final pubIq = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
        'id': 'p',
      });
      final item = pubIq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': nsBm2})
          .c('item', {'id': 'room@chat.example.com'});
      final conf = Element('conference', {
        'xmlns': nsBm2,
        'name': 'Synth Room',
        'autojoin': 'true',
      });
      conf.c('nick').t('Z');
      item.appendChild(conf);
      await c.iqCaller.request(pubIq);

      final res = await c.iqCaller.request(privateGetStorage());
      final storage =
          res.getChild('query', nsPriv)!.getChild('storage', nsBm1)!;
      final confs = storage.getChildren('conference');
      expect(confs.length, 1);
      expect(confs.first.attrs['jid'], 'room@chat.example.com');
      expect(confs.first.attrs['name'], 'Synth Room');
      expect(confs.first.attrs['autojoin'], 'true');
      expect(confs.first.getChildText('nick'), 'Z');
    });

    test('subsequent legacy set replaces whole list (removed jid is retracted)',
        () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      await c.iqCaller.request(privateSet(legacyStorage([
        {'jid': 'a@chat.example.com', 'name': 'A'},
        {'jid': 'b@chat.example.com', 'name': 'B'},
      ])));
      await c.iqCaller.request(privateSet(legacyStorage([
        {'jid': 'b@chat.example.com', 'name': 'B'},
        {'jid': 'c@chat.example.com', 'name': 'C'},
      ])));
      final bm = server.bookmarks2('alice@example.com');
      expect(bm.keys.toSet(), {'b@chat.example.com', 'c@chat.example.com'});
    });

    test('legacy get falls back to private XML when PEP empty', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      // Set something the conversion would NOT have touched: an empty
      // <storage/> still goes through legacy store. Then write a non-
      // conference custom element to private XML directly.
      final custom = Element('storage', {'xmlns': 'storage:custom'});
      custom.c('thing').t('x');
      await c.iqCaller.request(privateSet(custom));

      // Now get the legacy bookmarks slot — PEP is empty, so we expect
      // the empty placeholder echo (the standard XEP-0049 behavior).
      final res = await c.iqCaller.request(privateGetStorage());
      final storage =
          res.getChild('query', nsPriv)!.getChild('storage', nsBm1)!;
      expect(storage.getChildren('conference'), isEmpty);
    });

    test('legacy set with invalid jid is skipped, valid jids stored', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      await c.iqCaller.request(privateSet(legacyStorage([
        {'jid': 'not-a-jid'},
        {'jid': 'ok@chat.example.com', 'name': 'Ok'},
      ])));
      final bm = server.bookmarks2('alice@example.com');
      expect(bm.keys.toList(), ['ok@chat.example.com']);
    });
  });
}
