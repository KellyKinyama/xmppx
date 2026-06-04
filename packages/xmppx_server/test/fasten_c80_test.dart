import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0470 fastening (C80)', () {
    late Server server;
    const conf = 'conference.example.com';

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

    Future<List<Element>> collectMam(
      Client c, {
      Duration window = const Duration(milliseconds: 400),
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

    test('server disco advertises fasten:0', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(feats, contains(nsFasten));
    });

    test('1:1 body-less fastening is archived (XEP-0470 join)', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');

      // First, a regular message to anchor the conversation.
      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi'),
      );
      // Then a body-less fastening (XEP-0444 reaction shape).
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
        'id': 'fst-1',
      });
      final apply = m.c('apply-to', {'xmlns': nsFasten, 'id': 'orig-1'});
      apply
          .c('reactions', {'xmlns': 'urn:xmpp:reactions:0'})
          .c('reaction')
          .t('👍');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final collector = collectMam(alice);
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q1'});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final messages = await collector;
      // Should have the original body message AND the fastening.
      expect(messages.length, 2);
      final innerSecond = messages[1]
          .getChild('result', nsMam)!
          .getChild('forwarded', nsForward)!
          .getChild('message')!;
      final fast = innerSecond.getChild('apply-to', nsFasten);
      expect(fast, isNotNull);
      expect(fast!.attrs['id'], 'orig-1');
    });

    test('MUC body-less fastening is reflected + archived', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      const roomBare = 'r@$conf';

      await alice.send(
        Element('presence', {'to': '$roomBare/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await bob.send(
        Element('presence', {'to': '$roomBare/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // Anchor message.
      await alice.send(
        Element('message', {'to': roomBare, 'type': 'groupchat'})
          ..c('body').t('hello'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Capture bob's inbound stanzas to verify reflection.
      final inbound = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') inbound.add(e);
      });

      final fastening = Element('message', {
        'to': roomBare,
        'type': 'groupchat',
        'id': 'fst-m',
      });
      fastening
          .c('apply-to', {'xmlns': nsFasten, 'id': 'orig-m'})
          .c('reactions', {'xmlns': 'urn:xmpp:reactions:0'})
          .c('reaction')
          .t('🎉');
      await alice.send(fastening);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      final reflected = inbound.firstWhere(
        (m) => m.getChild('apply-to', nsFasten) != null,
        orElse: () => Element('none'),
      );
      expect(reflected.name, 'message');
      expect(reflected.getChild('apply-to', nsFasten)!.attrs['id'], 'orig-m');

      // MUC MAM query from bob.
      final collector = collectMam(bob);
      final iq = Element('iq', {'type': 'set', 'to': roomBare})
        ..c('query', {'xmlns': nsMam, 'queryid': 'qm'});
      await bob.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final msgs = await collector;
      final hasFastening = msgs.any((m) =>
          m
              .getChild('result', nsMam)
              ?.getChild('forwarded', nsForward)
              ?.getChild('message')
              ?.getChild('apply-to', nsFasten) !=
          null);
      expect(hasFastening, isTrue);
    });
  });
}
