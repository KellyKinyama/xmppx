// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C56: XEP-0203 Delayed Delivery audit. Two server-mediated paths
// hand the client a stanza that was held back in time:
//   (a) offline queue drain on the user's first available presence;
//   (b) MAM (XEP-0313) query result wrapped in <forwarded/>.
// Both MUST carry an XEP-0203 <delay xmlns='urn:xmpp:delay' from=...
// stamp='...'/> so the client can render the original timestamp.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String nsDelay = 'urn:xmpp:delay';

void main() {
  group('XEP-0203 delayed delivery (C56)', () {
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

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<Element> waitForMsg(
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

    test('offline drain stamps <delay from=domain stamp=...> on each msg',
        () async {
      final alice = await bind('alice@example.com', 's');
      // Bob offline.
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('body').t('hi bob');
      final beforeIso = DateTime.now().toUtc().toIso8601String();
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bob = await bind('bob@example.com', 's');
      final got = waitForMsg(
        bob,
        (m) => m.getChildText('body') == 'hi bob',
      );
      await bob.send(Element('presence'));
      final delivered = await got;

      final delay = delivered.getChild('delay', nsDelay);
      expect(delay, isNotNull, reason: 'offline msg lacks <delay/>');
      expect(delay!.attrs['from'], 'example.com');
      final stamp = delay.attrs['stamp']!;
      // Parses as ISO-8601 and is not in the future.
      final ts = DateTime.parse(stamp).toUtc();
      expect(ts.isBefore(DateTime.now().toUtc().add(const Duration(seconds: 5))),
          isTrue);
      expect(ts.isAfter(DateTime.parse(beforeIso).toUtc()
              .subtract(const Duration(seconds: 5))),
          isTrue);
    });

    test('MAM forwarded result carries <delay from=domain stamp=...>',
        () async {
      final alice = await bind('alice@example.com', 's');
      final bob = await bind('bob@example.com', 's');

      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('body').t('archived');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final results = <Element>[];
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('result', nsMam) != null) {
          results.add(e);
        }
      });
      final q = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q1'});
      await alice.iqCaller.request(q).timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(results, isNotEmpty);
      final fwd = results.first
          .getChild('result', nsMam)!
          .getChild('forwarded', nsForward)!;
      final delay = fwd.getChild('delay', nsDelay);
      expect(delay, isNotNull);
      expect(delay!.attrs['from'], 'example.com');
      expect(delay.attrs['stamp'], isNotEmpty);
      // stamp must parse.
      expect(() => DateTime.parse(delay.attrs['stamp']!), returnsNormally);
      // Don't bind to whether bob's event subscription consumed it.
      bob.toString(); // keep linter quiet
    });

    test('drained delay is preserved if client/server already stamped one',
        () async {
      // Sender pre-stamps a <delay/> (e.g. a gateway). The server must
      // NOT add a second <delay/>; the existing one stays.
      final alice = await bind('alice@example.com', 's');
      final m = Element(
        'message',
        {'to': 'bob@example.com', 'type': 'chat'},
      );
      m.c('body').t('relayed');
      m.c('delay', {
        'xmlns': nsDelay,
        'from': 'gateway.example.net',
        'stamp': '2020-01-02T03:04:05Z',
      });
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bob = await bind('bob@example.com', 's');
      final got = waitForMsg(
        bob,
        (m) => m.getChildText('body') == 'relayed',
      );
      await bob.send(Element('presence'));
      final delivered = await got;

      final delays =
          delivered.childElements.where((c) => c.name == 'delay').toList();
      expect(delays.length, 1);
      expect(delays.first.attrs['from'], 'gateway.example.net');
      expect(delays.first.attrs['stamp'], '2020-01-02T03:04:05Z');
    });
  });
}
