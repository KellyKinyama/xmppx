// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C57: XEP-0313 MAM filter/pagination polish. Exercises every advertised
// filter mode (with, start, end) and the full XEP-0059 RSM pagination
// surface (max, after, before-empty, count, first/last, complete).

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0313 MAM filter + RSM pagination (C57)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory(
          {'alice': 's', 'bob': 's', 'carol': 's'},
        ),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Element xData(Map<String, String> fields) {
      final x = Element('x', {'xmlns': nsXData, 'type': 'submit'});
      x
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsMam);
      fields.forEach((k, v) {
        x.c('field', {'var': k}).c('value').t(v);
      });
      return x;
    }

    Future<(List<Element>, Element)> runQuery(
      Client c, {
      Element? form,
      Element? rsm,
      String queryId = 'q',
    }) async {
      final results = <Element>[];
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('result', nsMam)?.attrs['queryid'] == queryId) {
          results.add(e);
        }
      };
      c.events.on('stanza', handler);
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      final q = iq.c('query', {'xmlns': nsMam, 'queryid': queryId});
      if (form != null) q.appendChild(form);
      if (rsm != null) q.appendChild(rsm);
      final fin = await c.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      c.events.off('stanza', handler);
      return (results, fin);
    }

    Element rsmSet(Map<String, String> kv, {Element? before}) {
      final s = Element('set', {'xmlns': nsRsm});
      kv.forEach((k, v) => s.c(k).t(v));
      if (before != null) s.appendChild(before);
      return s;
    }

    Future<void> seed(Client sender, String to, int n) async {
      for (var i = 0; i < n; i++) {
        final m = Element('message', {'to': to, 'type': 'chat'});
        m.c('body').t('msg-$i');
        await sender.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }

    test('with= filter narrows archive to one peer', () async {
      final alice = await bind('alice@example.com', 's');
      await bind('bob@example.com', 's');
      await bind('carol@example.com', 's');

      await seed(alice, 'bob@example.com', 3);
      await seed(alice, 'carol@example.com', 2);

      final (all, _) = await runQuery(alice);
      expect(all.length, 5);

      final (withBob, _) = await runQuery(
        alice,
        form: xData({'with': 'bob@example.com'}),
        queryId: 'qb',
      );
      expect(withBob.length, 3);

      final (withCarol, _) = await runQuery(
        alice,
        form: xData({'with': 'carol@example.com'}),
        queryId: 'qc',
      );
      expect(withCarol.length, 2);
    });

    test('start/end time filters restrict to date range', () async {
      final alice = await bind('alice@example.com', 's');
      await bind('bob@example.com', 's');

      await seed(alice, 'bob@example.com', 2);
      final mid = DateTime.now().toUtc();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await seed(alice, 'bob@example.com', 3);

      final (afterMid, _) = await runQuery(
        alice,
        form: xData({'start': mid.toIso8601String()}),
        queryId: 'q-after',
      );
      expect(afterMid.length, 3);

      final (beforeMid, _) = await runQuery(
        alice,
        form: xData({'end': mid.toIso8601String()}),
        queryId: 'q-before',
      );
      expect(beforeMid.length, 2);
    });

    test('RSM max + after paginates forward; final page is complete=true',
        () async {
      final alice = await bind('alice@example.com', 's');
      await bind('bob@example.com', 's');
      await seed(alice, 'bob@example.com', 5);

      // Page 1: first 2.
      var (page, fin) = await runQuery(
        alice,
        rsm: rsmSet({'max': '2'}),
        queryId: 'p1',
      );
      expect(page.length, 2);
      var finEl = fin.getChild('fin', nsMam)!;
      expect(finEl.attrs['complete'], 'false');
      var set = finEl.getChild('set', nsRsm)!;
      expect(set.getChildText('count'), '5');
      var lastId = set.getChildText('last')!;

      // Page 2: next 2 via after=<lastId>.
      (page, fin) = await runQuery(
        alice,
        rsm: rsmSet({'max': '2', 'after': lastId}),
        queryId: 'p2',
      );
      expect(page.length, 2);
      finEl = fin.getChild('fin', nsMam)!;
      expect(finEl.attrs['complete'], 'false');
      set = finEl.getChild('set', nsRsm)!;
      lastId = set.getChildText('last')!;

      // Page 3: remaining 1, complete=true.
      (page, fin) = await runQuery(
        alice,
        rsm: rsmSet({'max': '2', 'after': lastId}),
        queryId: 'p3',
      );
      expect(page.length, 1);
      finEl = fin.getChild('fin', nsMam)!;
      expect(finEl.attrs['complete'], 'true');
    });

    test('empty <before/> requests the last page', () async {
      final alice = await bind('alice@example.com', 's');
      await bind('bob@example.com', 's');
      await seed(alice, 'bob@example.com', 5);

      final set = Element('set', {'xmlns': nsRsm});
      set.c('max').t('2');
      set.c('before'); // empty
      final (page, fin) = await runQuery(alice, rsm: set, queryId: 'lp');
      expect(page.length, 2);
      // Last page IS complete (no further items after it).
      expect(fin.getChild('fin', nsMam)!.attrs['complete'], 'true');
      // The two ids should be the last two archived.
      final (all, _) = await runQuery(alice, queryId: 'all');
      final allIds = all
          .map((m) => m.getChild('result', nsMam)!.attrs['id']!)
          .toList();
      final pageIds = page
          .map((m) => m.getChild('result', nsMam)!.attrs['id']!)
          .toList();
      expect(pageIds, allIds.sublist(allIds.length - 2));
    });

    test('invalid start timestamp → bad-request', () async {
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq
          .c('query', {'xmlns': nsMam, 'queryid': 'bad'})
          .appendChild(xData({'start': 'not-a-date'}));
      late Object caught;
      try {
        await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
        fail('expected error');
      } on Object catch (e) {
        caught = e;
      }
      expect(caught.toString(), contains('bad-request'));
    });

    test('wrong FORM_TYPE → bad-request', () async {
      final alice = await bind('alice@example.com', 's');
      final x = Element('x', {'xmlns': nsXData, 'type': 'submit'});
      x
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t('not:the:right:ns');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq
          .c('query', {'xmlns': nsMam, 'queryid': 'wf'})
          .appendChild(x);
      late Object caught;
      try {
        await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
        fail('expected error');
      } on Object catch (e) {
        caught = e;
      }
      expect(caught.toString(), contains('bad-request'));
    });
  });
}
