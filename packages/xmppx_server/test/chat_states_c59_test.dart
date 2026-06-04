// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C59: XEP-0085 Chat State Notifications passthrough audit. The server
// must (a) advertise nsChatStates on its own disco#info, (b) deliver
// body-less chat-state-only <message/> stanzas on 1:1 chats, (c)
// preserve chat-state children on chat messages with a body, (d)
// deliver chat states inside MUC groupchat broadcasts, and (e)
// deliver chat states inside MUC private messages (PMs).

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0085 chat states passthrough (C59)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: 'conf.example.com'),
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

    Future<T> waitFor<T>(
      Client c,
      T? Function(Element s) match, {
      Duration timeout = const Duration(seconds: 3),
    }) {
      final completer = Completer<T>();
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is! Element) return;
        final v = match(e);
        if (v != null && !completer.isCompleted) completer.complete(v);
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    test('server disco#info advertises nsChatStates', () async {
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final res = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final feats = res
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((f) => f.attrs['var']);
      expect(feats, contains(nsChatStates));
    });

    test('body-less <composing/> on a 1:1 chat reaches the recipient',
        () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.getChild('composing', nsChatStates) == null) return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      )..c('composing', {'xmlns': nsChatStates});
      await alice.send(m);
      final delivered = await got;
      expect(delivered.getChildText('body'), isNull);
      expect(delivered.getChild('composing', nsChatStates), isNotNull);
    });

    test('chat message preserves chat-state child alongside body', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.getChildText('body') != 'hi') return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('body').t('hi');
      m.c('active', {'xmlns': nsChatStates});
      await alice.send(m);
      final delivered = await got;
      expect(delivered.getChild('active', nsChatStates), isNotNull);
    });

    test('all five XEP-0085 chat states pass through on a 1:1 chat',
        () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      const states = [
        'active',
        'composing',
        'paused',
        'inactive',
        'gone',
      ];
      for (final st in states) {
        final got = waitFor<Element>(bob, (s) {
          if (s.name != 'message') return null;
          if (s.getChild(st, nsChatStates) == null) return null;
          return s;
        });
        final m = Element(
          'message',
          {'to': 'bob@example.com', 'type': 'chat'},
        )..c(st, {'xmlns': nsChatStates});
        await alice.send(m);
        await got;
      }
    });

    test('MUC groupchat broadcast carries <composing/>', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      await alice.send(
        Element('presence', {'to': 'r1@conf.example.com/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await bob.send(
        Element('presence', {'to': 'r1@conf.example.com/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.attrs['type'] != 'groupchat') return null;
        if (s.getChild('composing', nsChatStates) == null) return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'r1@conf.example.com', 'type': 'groupchat'},
      )..c('composing', {'xmlns': nsChatStates});
      await alice.send(m);
      await got;
    });

    test('MUC private message carries <paused/>', () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      await alice.send(
        Element('presence', {'to': 'r1@conf.example.com/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await bob.send(
        Element('presence', {'to': 'r1@conf.example.com/Bob'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final got = waitFor<Element>(bob, (s) {
        if (s.name != 'message') return null;
        if (s.getChild('paused', nsChatStates) == null) return null;
        return s;
      });
      final m = Element(
        'message',
        {'to': 'r1@conf.example.com/Bob', 'type': 'chat'},
      )..c('paused', {'xmlns': nsChatStates});
      await alice.send(m);
      await got;
    });
  });
}
