import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0486 MUC avatars (C79)', () {
    late Server server;
    const conf = 'conference.example.com';
    const roomBare = 'r@$conf';

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<void> createRoom(Client c, String nick) async {
      await c.send(
        Element('presence', {'to': '$roomBare/$nick'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    Element publish(String node, Element payload, {String itemId = 'current'}) {
      final iq = Element('iq', {'type': 'set', 'to': roomBare});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': node})
          .c('item', {'id': itemId})
          .appendChild(payload);
      return iq;
    }

    Element fetch(String node) {
      final iq = Element('iq', {'type': 'get', 'to': roomBare});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('items', {'node': node});
      return iq;
    }

    test('room disco#info advertises avatar:data + avatar:metadata', () async {
      final alice = await bind('alice@example.com');
      await createRoom(alice, 'Alice');
      final iq = Element('iq', {'type': 'get', 'to': roomBare})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(feats, containsAll([nsAvatarData, nsAvatarMetadata]));
    });

    test('owner publishes data + metadata; anyone can fetch them', () async {
      final alice = await bind('alice@example.com');
      await createRoom(alice, 'Alice');

      final data = Element('data', {'xmlns': nsAvatarData})
        ..t(base64.encode([0x89, 0x50, 0x4e, 0x47]));
      final r1 = await alice.iqCaller.request(publish(nsAvatarData, data));
      expect(r1.attrs['type'], 'result');

      final meta = Element('metadata', {'xmlns': nsAvatarMetadata});
      meta.c('info', {
        'id': 'abc',
        'bytes': '4',
        'type': 'image/png',
      });
      final r2 = await alice.iqCaller.request(publish(nsAvatarMetadata, meta));
      expect(r2.attrs['type'], 'result');

      final bob = await bind('bob@example.com');
      final fetched = await bob.iqCaller.request(fetch(nsAvatarMetadata));
      final item = fetched
          .getChild('pubsub', nsPubsub)!
          .getChild('items')!
          .getChild('item')!;
      expect(item.getChild('metadata', nsAvatarMetadata), isNotNull);
      expect(
        item.getChild('metadata', nsAvatarMetadata)!.getChild('info')!.attrs['id'],
        'abc',
      );
    });

    test('non-owner publish is forbidden', () async {
      final alice = await bind('alice@example.com');
      await createRoom(alice, 'Alice');
      final bob = await bind('bob@example.com');
      await bob.send(
        Element('presence', {'to': '$roomBare/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final meta = Element('metadata', {'xmlns': nsAvatarMetadata});
      expect(
        () => bob.iqCaller.request(publish(nsAvatarMetadata, meta)),
        throwsA(
          isA<StanzaError>().having((e) => e.condition, 'condition', 'forbidden'),
        ),
      );
    });

    test('wrong payload element is rejected with bad-request', () async {
      final alice = await bind('alice@example.com');
      await createRoom(alice, 'Alice');
      final bogus = Element('bogus', {'xmlns': nsAvatarMetadata});
      expect(
        () => alice.iqCaller.request(publish(nsAvatarMetadata, bogus)),
        throwsA(
          isA<StanzaError>().having((e) => e.condition, 'condition', 'bad-request'),
        ),
      );
    });

    test('fetch before any publish returns item-not-found', () async {
      final alice = await bind('alice@example.com');
      await createRoom(alice, 'Alice');
      expect(
        () => alice.iqCaller.request(fetch(nsAvatarData)),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'item-not-found',
          ),
        ),
      );
    });
  });
}
