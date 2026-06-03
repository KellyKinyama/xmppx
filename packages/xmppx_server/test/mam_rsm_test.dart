import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server MAM + XEP-0059 RSM', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<List<Element>> collectMam(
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

    Element mamQuery({int? max, String? after, bool beforeEmpty = false}) {
      final q = Element('query', {'xmlns': nsMam, 'queryid': 'rsm'});
      final set = q.c('set', {'xmlns': nsRsm});
      if (max != null) set.c('max').t('$max');
      if (after != null) set.c('after').t(after);
      if (beforeEmpty) set.c('before');
      return Element('iq', {'type': 'set', 'to': 'example.com'})
        ..appendChild(q);
    }

    String resultId(Element msg) => msg.getChild('result', nsMam)!.attrs['id']!;

    test(
      'paginates archive with <max>, exposes <count> and <first/last>',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        await bind('bob@example.com', 'hunter2');

        for (var i = 0; i < 5; i++) {
          await alice.send(
            Element('message', {'to': 'bob@example.com', 'type': 'chat'})
              ..c('body').t('msg-$i'),
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));

        final collector = collectMam(alice);
        final reply = await alice.iqCaller
            .request(mamQuery(max: 2))
            .timeout(const Duration(seconds: 3));
        final page = await collector;
        expect(page.length, 2);

        final fin = reply.getChild('fin', nsMam)!;
        expect(fin.attrs['complete'], 'false');
        final set = fin.getChild('set', nsRsm)!;
        expect(set.getChildText('count'), '5');
        final first = set.getChild('first')!;
        expect(first.attrs['index'], '0');
        expect(first.text, resultId(page.first));
        expect(set.getChildText('last'), resultId(page.last));
      },
    );

    test('after=ID returns the next page', () async {
      final alice = await bind('alice@example.com', 'secret');
      await bind('bob@example.com', 'hunter2');

      for (var i = 0; i < 5; i++) {
        await alice.send(
          Element('message', {'to': 'bob@example.com', 'type': 'chat'})
            ..c('body').t('m-$i'),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // First page (max=2)
      var collector = collectMam(alice);
      await alice.iqCaller
          .request(mamQuery(max: 2))
          .timeout(const Duration(seconds: 3));
      final first = await collector;
      final lastIdOfFirstPage = resultId(first.last);

      // Second page after that id
      collector = collectMam(alice);
      final reply = await alice.iqCaller
          .request(mamQuery(max: 2, after: lastIdOfFirstPage))
          .timeout(const Duration(seconds: 3));
      final second = await collector;
      expect(second.length, 2);
      final fin = reply.getChild('fin', nsMam)!;
      expect(fin.attrs['complete'], 'false');
      final setEl = fin.getChild('set', nsRsm)!;
      expect(setEl.getChild('first')!.attrs['index'], '2');

      // Third page completes
      final lastSecond = resultId(second.last);
      collector = collectMam(alice);
      final reply3 = await alice.iqCaller
          .request(mamQuery(max: 2, after: lastSecond))
          .timeout(const Duration(seconds: 3));
      final third = await collector;
      expect(third.length, 1);
      expect(reply3.getChild('fin', nsMam)!.attrs['complete'], 'true');
    });

    test('empty <before/> returns the last page', () async {
      final alice = await bind('alice@example.com', 'secret');
      await bind('bob@example.com', 'hunter2');

      for (var i = 0; i < 5; i++) {
        await alice.send(
          Element('message', {'to': 'bob@example.com', 'type': 'chat'})
            ..c('body').t('z-$i'),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));

      final collector = collectMam(alice);
      final reply = await alice.iqCaller
          .request(mamQuery(max: 2, beforeEmpty: true))
          .timeout(const Duration(seconds: 3));
      final page = await collector;
      expect(page.length, 2);
      final fin = reply.getChild('fin', nsMam)!;
      expect(fin.attrs['complete'], 'true');
      final setEl = fin.getChild('set', nsRsm)!;
      expect(setEl.getChild('first')!.attrs['index'], '3');
      expect(setEl.getChildText('count'), '5');
    });
  });
}
