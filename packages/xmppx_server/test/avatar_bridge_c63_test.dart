// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C63: XEP-0398 PEP / vCard avatar bridging. A vCard with an inline
// <PHOTO/><BINVAL/> is mirrored to the user's
// urn:xmpp:avatar:data + urn:xmpp:avatar:metadata PEP nodes (item id =
// sha1(bytes)), and PEP avatar publishes are mirrored back into the
// vCard PHOTO. Server advertises both avatar namespaces on disco.

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const nsAvData = 'urn:xmpp:avatar:data';
const nsAvMeta = 'urn:xmpp:avatar:metadata';
const nsVCard = 'vcard-temp';
const nsPubsub = 'http://jabber.org/protocol/pubsub';
const nsDiscoInfo = 'http://jabber.org/protocol/disco#info';

void main() {
  group('XEP-0398 PEP/vCard avatar bridging (C63)', () {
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

    final bytes = List<int>.generate(32, (i) => i);
    final b64 = base64.encode(bytes);
    final hash = sha1.convert(bytes).toString();

    test('disco advertises avatar:data, avatar:metadata, +notify', () async {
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
      expect(feats.contains(nsAvData), isTrue);
      expect(feats.contains(nsAvMeta), isTrue);
      expect(feats.contains('$nsAvMeta+notify'), isTrue);
    });

    test('vCard PHOTO set mirrors into PEP avatar nodes', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      final iq = Element('iq', {'type': 'set', 'id': 'v1'});
      final vc = iq.c('vCard', {'xmlns': nsVCard});
      final p = vc.c('PHOTO');
      p.c('TYPE').t('image/png');
      p.c('BINVAL').t(b64);
      final res = await c.iqCaller.request(iq);
      expect(res.attrs['type'], 'result');

      // server-side PEP store now has data + metadata items keyed by hash.
      final data = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsAvData);
      expect(data.length, 1);
      expect(data.last.id, hash);
      expect(
        data.last.payload.text.replaceAll(RegExp(r'\s+'), ''),
        b64,
      );

      final meta = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsAvMeta);
      expect(meta.length, 1);
      expect(meta.last.id, hash);
      final info = meta.last.payload.getChild('info');
      expect(info, isNotNull);
      expect(info!.attrs['id'], hash);
      expect(info.attrs['type'], 'image/png');
      expect(info.attrs['bytes'], '32');
    });

    test('PEP avatar publish mirrors into vCard PHOTO', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');

      // Publish metadata first so type is known.
      final metaIq = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
        'id': 'm1',
      });
      final mPub = metaIq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': nsAvMeta})
          .c('item', {'id': hash});
      final mPayload = Element('metadata', {'xmlns': nsAvMeta});
      mPayload.c('info', {
        'id': hash,
        'bytes': '32',
        'type': 'image/jpeg',
      });
      mPub.appendChild(mPayload);
      await c.iqCaller.request(metaIq);

      // Then publish the data.
      final dataIq = Element('iq', {
        'type': 'set',
        'to': 'alice@example.com',
        'id': 'd1',
      });
      final dPub = dataIq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': nsAvData})
          .c('item', {'id': hash});
      dPub.appendChild(Element('data', {'xmlns': nsAvData})..t(b64));
      await c.iqCaller.request(dataIq);

      // vCard should now have PHOTO/BINVAL == b64 with type image/jpeg.
      final getIq = Element('iq', {'type': 'get', 'id': 'g'})
        ..c('vCard', {'xmlns': nsVCard});
      final res = await c.iqCaller.request(getIq);
      final photo = res.getChild('vCard', nsVCard)!.getChild('PHOTO');
      expect(photo, isNotNull);
      expect(photo!.getChildText('TYPE'), 'image/jpeg');
      expect(
        photo.getChildText('BINVAL')!.replaceAll(RegExp(r'\s+'), ''),
        b64,
      );
    });

    test('republishing same hash does not feedback-loop', () async {
      final c = await bind('alice@example.com', 's', resource: 'r1');
      // vCard set triggers PEP publish.
      final iq = Element('iq', {'type': 'set', 'id': 'v1'});
      final vc = iq.c('vCard', {'xmlns': nsVCard});
      final p = vc.c('PHOTO');
      p.c('TYPE').t('image/png');
      p.c('BINVAL').t(b64);
      await c.iqCaller.request(iq);

      final dataBefore = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsAvData)
          .length;
      // Identical second vCard set must not append a duplicate PEP item.
      await c.iqCaller.request(iq);
      final dataAfter = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsAvData)
          .length;
      expect(dataAfter, dataBefore);
    });
  });
}
