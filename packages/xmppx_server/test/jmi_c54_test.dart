// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C54: XEP-0353 Jingle Message Initiation. The server treats JMI
// stanzas as ordinary <message/> traffic: `<propose>` is forked to all
// of the callee's online resources, `<accept>`/`<proceed>` reaches the
// addressed full JID, `<reject>`/`<retract>` is fanned to every full
// JID of the targeted bare account, and a `<propose>` with the
// XEP-0334 `<store/>` hint survives offline storage for delivery when
// the callee comes online.

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String nsJmi = 'urn:xmpp:jingle-message:0';
const String nsRtp = 'urn:xmpp:jingle:apps:rtp:1';

void main() {
  group('XEP-0353 Jingle Message Initiation (C54)', () {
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

    Future<Element> waitForJmi(
      Client c,
      String childName, {
      Duration timeout = const Duration(seconds: 3),
    }) {
      final completer = Completer<Element>();
      late final void Function(Object?, [Object?]) handler;
      handler = (Object? e, [Object? _]) {
        if (e is! Element || e.name != 'message') return;
        final child = e.getChild(childName, nsJmi);
        if (child == null) return;
        if (!completer.isCompleted) completer.complete(e);
      };
      c.events.on('stanza', handler);
      return completer.future.timeout(timeout).whenComplete(() {
        c.events.off('stanza', handler);
      });
    }

    Element proposeMsg(String to, String sid) {
      final m = Element('message', {'to': to, 'type': 'chat'});
      m
          .c('propose', {'xmlns': nsJmi, 'id': sid})
          .c('description', {'xmlns': nsRtp, 'media': 'audio'});
      m.c('store', {'xmlns': nsHints});
      return m;
    }

    test('<propose> to bare JID forks to all online resources of callee',
        () async {
      final alice = await bind('alice@example.com', 's', resource: 'laptop');
      final bobPhone =
          await bind('bob@example.com', 's', resource: 'phone');
      final bobTablet =
          await bind('bob@example.com', 's', resource: 'tablet');

      final phoneGot = waitForJmi(bobPhone, 'propose');
      final tabletGot = waitForJmi(bobTablet, 'propose');
      await alice.send(proposeMsg('bob@example.com', 'sid-1'));

      final p = await phoneGot;
      final t = await tabletGot;
      for (final got in [p, t]) {
        expect(got.attrs['from'], 'alice@example.com/laptop');
        final prop = got.getChild('propose', nsJmi)!;
        expect(prop.attrs['id'], 'sid-1');
        expect(prop.getChild('description', nsRtp)!.attrs['media'], 'audio');
      }
    });

    test('<proceed> to full JID is delivered to that exact resource only',
        () async {
      final aliceLaptop =
          await bind('alice@example.com', 's', resource: 'laptop');
      final aliceDesktop =
          await bind('alice@example.com', 's', resource: 'desktop');
      final bob = await bind('bob@example.com', 's', resource: 'phone');

      final laptopGot = waitForJmi(aliceLaptop, 'proceed');
      final desktopOther = <Element>[];
      aliceDesktop.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('proceed', nsJmi) != null) {
          desktopOther.add(e);
        }
      });

      final m = Element(
        'message',
        {'to': 'alice@example.com/laptop', 'type': 'chat'},
      );
      m.c('proceed', {'xmlns': nsJmi, 'id': 'sid-1'});
      await bob.send(m);

      final got = await laptopGot;
      expect(got.attrs['from'], 'bob@example.com/phone');
      expect(got.getChild('proceed', nsJmi)!.attrs['id'], 'sid-1');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(desktopOther, isEmpty);
    });

    test('<reject> to bare JID forks to every resource of caller', () async {
      final aliceLaptop =
          await bind('alice@example.com', 's', resource: 'laptop');
      final aliceDesktop =
          await bind('alice@example.com', 's', resource: 'desktop');
      final bob = await bind('bob@example.com', 's', resource: 'phone');

      final laptopGot = waitForJmi(aliceLaptop, 'reject');
      final desktopGot = waitForJmi(aliceDesktop, 'reject');

      final m =
          Element('message', {'to': 'alice@example.com', 'type': 'chat'});
      m
          .c('reject', {'xmlns': nsJmi, 'id': 'sid-1'})
          .c('reason')
          .c('busy');
      await bob.send(m);

      final l = await laptopGot;
      final d = await desktopGot;
      for (final got in [l, d]) {
        expect(got.attrs['from'], 'bob@example.com/phone');
        final reject = got.getChild('reject', nsJmi)!;
        expect(reject.attrs['id'], 'sid-1');
        expect(reject.getChild('reason')!.getChild('busy'), isNotNull);
      }
    });

    test('<propose> with <store/> hint survives offline storage', () async {
      final alice = await bind('alice@example.com', 's', resource: 'laptop');
      // Bob is OFFLINE.
      await alice.send(proposeMsg('bob@example.com', 'sid-call'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bob = await bind('bob@example.com', 's', resource: 'phone');
      final got = waitForJmi(bob, 'propose');
      // Offline drain triggers on initial available presence.
      await bob.send(Element('presence'));
      final m = await got;
      expect(m.getChild('propose', nsJmi)!.attrs['id'], 'sid-call');
      expect(m.attrs['from'], 'alice@example.com/laptop');
    });

    test('<retract> to bare JID is forked to all caller resources', () async {
      final aliceLaptop =
          await bind('alice@example.com', 's', resource: 'laptop');
      final aliceDesktop =
          await bind('alice@example.com', 's', resource: 'desktop');
      final bob = await bind('bob@example.com', 's', resource: 'phone');

      final laptopGot = waitForJmi(aliceLaptop, 'retract');
      final desktopGot = waitForJmi(aliceDesktop, 'retract');
      // Caller retracts (sender = alice → addressed to bob bare).
      // XEP-0353 actually says retract is sent by initiator to bare JID
      // of the callee; verify by having bob send retract back as the
      // simpler symmetric case — routing semantics are the same.
      final m =
          Element('message', {'to': 'alice@example.com', 'type': 'chat'});
      m.c('retract', {'xmlns': nsJmi, 'id': 'sid-1'});
      await bob.send(m);

      await laptopGot;
      await desktopGot;
    });
  });
}
