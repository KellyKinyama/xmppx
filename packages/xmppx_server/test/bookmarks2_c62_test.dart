// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C62: XEP-0402 bookmarks 2 over PEP. The server advertises
// urn:xmpp:bookmarks:1 and urn:xmpp:bookmarks:1+notify on
// disco#info, validates that publishes to the bookmarks:1 node
// carry a <conference xmlns='urn:xmpp:bookmarks:1'/> payload with
// a JID item id, and exposes a `bookmarks2()` accessor for tests.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;

const nsBm = 'urn:xmpp:bookmarks:1';
const nsPubsub = 'http://jabber.org/protocol/pubsub';
const nsDiscoInfo = 'http://jabber.org/protocol/disco#info';

void main() {
  group('XEP-0402 bookmarks 2 (C62)', () {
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

    Element publishConferenceIq({
      required String to,
      required String itemId,
      required Element conference,
    }) {
      final iq = Element('iq', {'type': 'set', 'to': to, 'id': 'p1'});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': nsBm})
          .c('item', {'id': itemId})
          .appendChild(conference);
      return iq;
    }

    Element conference({
      String? name,
      bool? autojoin,
      String? nick,
    }) {
      final c = Element('conference', {
        'xmlns': nsBm,
        if (name != null) 'name': name,
        if (autojoin != null) 'autojoin': autojoin ? 'true' : 'false',
      });
      if (nick != null) c.c('nick').t(nick);
      return c;
    }

    test('disco advertises bookmarks:1 and +notify', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = Element('iq', {
        'type': 'get',
        'to': 'example.com',
        'id': 'd',
      })..c('query', {'xmlns': nsDiscoInfo});
      final res = await c.iqCaller.request(iq);
      final feats = res
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .whereType<String>()
          .toSet();
      expect(feats.contains(nsBm), isTrue);
      expect(feats.contains('$nsBm+notify'), isTrue);
    });

    test('publish + retrieve via accessor', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room@chat.example.com',
        conference: conference(name: 'Room', autojoin: true, nick: 'A'),
      );
      final res = await c.iqCaller.request(iq);
      expect(res.attrs['type'], 'result');

      final stored = server.bookmarks2('alice@example.com');
      expect(stored.keys.toList(), ['room@chat.example.com']);
      final conf = stored['room@chat.example.com']!;
      expect(conf.name, 'conference');
      expect(conf.attrs['xmlns'], nsBm);
      expect(conf.attrs['name'], 'Room');
      expect(conf.attrs['autojoin'], 'true');
      expect(conf.getChildText('nick'), 'A');
    });

    test('reject non-conference payload', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room@chat.example.com',
        conference: Element('bookmark', {'xmlns': nsBm}),
      );
      try {
        await c.iqCaller.request(iq);
        fail('expected bad-request');
      } on StanzaError catch (e) {
        expect(e.condition, 'bad-request');
      }
      expect(server.bookmarks2('alice@example.com'), isEmpty);
    });

    test('reject conference with wrong namespace', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room@chat.example.com',
        conference: Element('conference', {'xmlns': 'storage:bookmarks'}),
      );
      try {
        await c.iqCaller.request(iq);
        fail('expected bad-request');
      } on StanzaError catch (e) {
        expect(e.condition, 'bad-request');
      }
    });

    test('reject non-JID item id', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'not-a-jid',
        conference: conference(name: 'Room'),
      );
      try {
        await c.iqCaller.request(iq);
        fail('expected bad-request');
      } on StanzaError catch (e) {
        expect(e.condition, 'bad-request');
      }
    });

    test('republish same id replaces, second id coexists', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      await c.iqCaller.request(publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room1@chat.example.com',
        conference: conference(name: 'One'),
      ));
      await c.iqCaller.request(publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room2@chat.example.com',
        conference: conference(name: 'Two'),
      ));
      await c.iqCaller.request(publishConferenceIq(
        to: 'alice@example.com',
        itemId: 'room1@chat.example.com',
        conference: conference(name: 'One Renamed', autojoin: true),
      ));
      final stored = server.bookmarks2('alice@example.com');
      expect(stored.length, 2);
      expect(stored['room1@chat.example.com']!.attrs['name'], 'One Renamed');
      expect(stored['room1@chat.example.com']!.attrs['autojoin'], 'true');
      expect(stored['room2@chat.example.com']!.attrs['name'], 'Two');
    });
  });
}
