// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C52: XEP-0334 Message Processing Hints (no-store, no-permanent-store,
// store) honored by offline storage and MAM.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0334 hints (C52)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<List<Element>> _collectMam(
      Client c, {
      Duration window = const Duration(milliseconds: 300),
    }) async {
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

    Future<List<Element>> _queryMam(Client c) async {
      final collector = _collectMam(c);
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q'});
      await c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      return collector;
    }

    test('plain chat IS archived (baseline)', () async {
      final alice = await _bind('alice@example.com', 's');
      await _bind('bob@example.com', 's');
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      });
      m.c('body').t('plain');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final results = await _queryMam(alice);
      expect(results.length, 1);
    });

    test('<no-store/> skips MAM AND offline storage', () async {
      final alice = await _bind('alice@example.com', 's');
      // Bob is OFFLINE — would normally enqueue.
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      });
      m.c('body').t('secret');
      m.c('no-store', {'xmlns': nsHints});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Sender archive: empty.
      final senderResults = await _queryMam(alice);
      expect(senderResults, isEmpty);

      // Recipient comes online: no offline delivery.
      final bob = await _bind('bob@example.com', 's');
      final got = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'secret') {
          got.add(e);
        }
      });
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(got, isEmpty);
    });

    test('<no-permanent-store/> skips MAM but allows offline delivery',
        () async {
      final alice = await _bind('alice@example.com', 's');
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      });
      m.c('body').t('volatile');
      m.c('no-permanent-store', {'xmlns': nsHints});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Not in alice's archive.
      final results = await _queryMam(alice);
      expect(results, isEmpty);

      // But IS in bob's offline queue.
      final bob = await _bind('bob@example.com', 's');
      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'volatile' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.send(Element('presence'));
      await got.future.timeout(const Duration(seconds: 2));
    });

    test('<store/> forces archive of a headline message', () async {
      final alice = await _bind('alice@example.com', 's');
      final bob = await _bind('bob@example.com', 's');
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'headline',
      });
      m.c('body').t('news flash');
      m.c('store', {'xmlns': nsHints});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // Drain stanzas on bob to avoid background noise.
      bob.events.on('stanza', (Object? _, [Object? __]) {});

      final results = await _queryMam(alice);
      expect(results.length, 1);
    });

    test('headline WITHOUT hint is NOT archived (regression)', () async {
      final alice = await _bind('alice@example.com', 's');
      await _bind('bob@example.com', 's');
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'headline',
      });
      m.c('body').t('news');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final results = await _queryMam(alice);
      expect(results, isEmpty);
    });
  });
}
