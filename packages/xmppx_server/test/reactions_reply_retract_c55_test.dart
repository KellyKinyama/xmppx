// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C55: lightweight payload-passthrough verification for the modern
// message-decoration XEPs that ride on top of ordinary <message/>:
//   - XEP-0444 Message Reactions (urn:xmpp:reactions:0)
//   - XEP-0461 Message Replies   (urn:xmpp:reply:0)
//   - XEP-0424 Message Retraction (urn:xmpp:message-retract:1)
// The server must NOT mangle, strip, or reorder these children, they
// must reach the recipient intact, they must be carbon-copied to the
// sender's other resources (XEP-0280), and they must be MAM-archived
// (XEP-0313) the same as any other chat body.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String nsRetract = 'urn:xmpp:message-retract:1';
const String nsFallback = 'urn:xmpp:fallback:0';

void main() {
  group('reactions / reply / retract passthrough (C55)', () {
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

    Future<Element> waitForMsgWith(
      Client c,
      bool Function(Element m) match, {
      Duration timeout = const Duration(seconds: 3),
    }) {
      final completer = Completer<Element>();
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is! Element || e.name != 'message') return;
        if (!match(e)) return;
        if (!completer.isCompleted) completer.complete(e);
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    Future<List<Element>> queryMam(Client c) async {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('result', nsMam) != null) {
          out.add(e);
        }
      });
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q'});
      await c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return out;
    }

    test('XEP-0444 reactions reach recipient intact', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      final got = waitForMsgWith(
        bob,
        (m) => m.getChild('reactions', nsReactions) != null,
      );
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      final r = m.c('reactions', {'xmlns': nsReactions, 'id': 'msg-42'});
      r.c('reaction').t('👍');
      r.c('reaction').t('🎉');
      m.c('store', {'xmlns': nsHints});
      await alice.send(m);

      final delivered = await got;
      final reactions =
          delivered.getChild('reactions', nsReactions)!;
      expect(reactions.attrs['id'], 'msg-42');
      final emojis =
          reactions.getChildren('reaction').map((r) => r.text).toList();
      expect(emojis, ['👍', '🎉']);
    });

    test('XEP-0461 reply preserves <reply/> + fallback body', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      final got = waitForMsgWith(
        bob,
        (m) => m.getChild('reply', nsReply) != null,
      );
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('reply', {
        'xmlns': nsReply,
        'to': 'alice@example.com/laptop',
        'id': 'orig-1',
      });
      m.c('body').t('> hi\nhello back');
      m.c('fallback', {'xmlns': nsFallback, 'for': nsReply})
          .c('body', {'start': '0', 'end': '5'});
      await alice.send(m);

      final delivered = await got;
      final reply = delivered.getChild('reply', nsReply)!;
      expect(reply.attrs['id'], 'orig-1');
      expect(reply.attrs['to'], 'alice@example.com/laptop');
      final fb = delivered.getChild('fallback', nsFallback)!;
      expect(fb.attrs['for'], nsReply);
      expect(fb.getChild('body')!.attrs['start'], '0');
    });

    test('XEP-0424 retract reaches recipient intact', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      final got = waitForMsgWith(
        bob,
        (m) => m.getChild('retract', nsRetract) != null,
      );
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('retract', {'xmlns': nsRetract, 'id': 'orig-9'});
      m.c('fallback', {'xmlns': nsFallback, 'for': nsRetract});
      m.c('body').t('This person attempted to retract a message.');
      m.c('store', {'xmlns': nsHints});
      await alice.send(m);

      final delivered = await got;
      final ret = delivered.getChild('retract', nsRetract)!;
      expect(ret.attrs['id'], 'orig-9');
      final fb = delivered.getChild('fallback', nsFallback)!;
      expect(fb.attrs['for'], nsRetract);
    });

    test('reactions are carbon-copied to sender\'s other resources',
        () async {
      final aliceLaptop = await bind(
        'alice@example.com',
        's',
        resource: 'laptop',
      );
      final aliceDesktop = await bind(
        'alice@example.com',
        's',
        resource: 'desktop',
      );
      await bind('bob@example.com', 's');

      // Enable carbons on the desktop.
      final enableIq = Element('iq', {'type': 'set'})
        ..c('enable', {'xmlns': nsCarbons2});
      await aliceDesktop.iqCaller
          .request(enableIq)
          .timeout(const Duration(seconds: 3));

      final carbon = waitForMsgWith(
        aliceDesktop,
        (m) {
          final sent = m.getChild('sent', nsCarbons2);
          if (sent == null) return false;
          final fwd = sent.getChild('forwarded', nsForward);
          final inner = fwd?.getChild('message');
          return inner?.getChild('reactions', nsReactions) != null;
        },
      );

      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m
          .c('reactions', {'xmlns': nsReactions, 'id': 'msg-1'})
          .c('reaction')
          .t('❤');
      m.c('store', {'xmlns': nsHints});
      await aliceLaptop.send(m);

      await carbon;
    });

    test('reply/retract/reaction all archive to MAM (sender side)',
        () async {
      final alice = await bind('alice@example.com', 's');
      await bind('bob@example.com', 's');

      for (final m in [
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('reactions', {'xmlns': nsReactions, 'id': 'm1'})
              .c('reaction').t('+')
          ..c('store', {'xmlns': nsHints}),
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('reply', {
            'xmlns': nsReply,
            'to': 'alice@example.com',
            'id': 'm1',
          })
          ..c('body').t('ok'),
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('retract', {'xmlns': nsRetract, 'id': 'm1'})
          ..c('body').t('retracted'),
      ]) {
        await alice.send(m);
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));

      final results = await queryMam(alice);
      // Each chat message is archived exactly once on sender side.
      expect(results.length, 3);
      final hasReactions = results.any((r) {
        final inner = r
            .getChild('result', nsMam)
            ?.getChild('forwarded', nsForward)
            ?.getChild('message');
        return inner?.getChild('reactions', nsReactions) != null;
      });
      final hasReply = results.any((r) {
        final inner = r
            .getChild('result', nsMam)
            ?.getChild('forwarded', nsForward)
            ?.getChild('message');
        return inner?.getChild('reply', nsReply) != null;
      });
      final hasRetract = results.any((r) {
        final inner = r
            .getChild('result', nsMam)
            ?.getChild('forwarded', nsForward)
            ?.getChild('message');
        return inner?.getChild('retract', nsRetract) != null;
      });
      expect(hasReactions, isTrue);
      expect(hasReply, isTrue);
      expect(hasRetract, isTrue);
    });
  });
}
