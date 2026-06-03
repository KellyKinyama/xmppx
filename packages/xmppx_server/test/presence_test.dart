import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Wait for the first stanza on [c] that matches [test]. Times out at 3s.
Future<Element> _firstStanza(
  Client c,
  bool Function(Element) test, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final got = Completer<Element>();
  c.events.on('stanza', (Object? e, [Object? _]) {
    if (e is Element && test(e) && !got.isCompleted) {
      got.complete(e);
    }
  });
  return got.future.timeout(timeout);
}

void main() {
  group('xmppx_server presence subscription', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(
      String jid,
      String password, {
      String? resource,
    }) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: password)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('subscribe is routed to contact with bare-from stamped', () async {
      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');

      final got = _firstStanza(
        bob,
        (e) => e.name == 'presence' && e.attrs['type'] == 'subscribe',
      );

      final sub = Element('presence', {
        'type': 'subscribe',
        'to': 'bob@example.com',
      });
      await alice.send(sub);

      final received = await got;
      expect(received.attrs['from'], 'alice@example.com');
      expect(received.attrs['to'], 'bob@example.com');
    });

    test('subscribe + subscribed updates both rosters with pushes', () async {
      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');

      // Bob must receive the subscribe before he can approve it.
      final bobGotSubscribe = _firstStanza(
        bob,
        (e) => e.name == 'presence' && e.attrs['type'] == 'subscribe',
      );

      // RFC 6121 §3.1.5: Alice gets an immediate roster push carrying
      // ask='subscribe' on the new item before Bob has approved.
      final aliceAskPush = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            (e.getChild('query', nsRoster)?.getChild('item')?.attrs['ask']) ==
                'subscribe',
      );
      // After Bob approves, Alice gets a second push carrying subscription='to'
      // AND a 'subscribed' presence stanza in response.
      final aliceToPush = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            (e.getChild('query', nsRoster)?.getChild('item')?.attrs[
                    'subscription']) ==
                'to',
      );
      final aliceSubscribed = _firstStanza(
        alice,
        (e) => e.name == 'presence' && e.attrs['type'] == 'subscribed',
      );

      // Bob will get a roster push too (subscription='from').
      final bobRosterPush = _firstStanza(
        bob,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null,
      );

      // Step 1: Alice subscribes to Bob.
      await alice.send(
        Element('presence', {'type': 'subscribe', 'to': 'bob@example.com'}),
      );
      await bobGotSubscribe;

      // Alice's ask='subscribe' push lands before Bob's reply.
      final aAsk = await aliceAskPush;
      final aAskItem = aAsk.getChild('query', nsRoster)!.getChild('item')!;
      expect(aAskItem.attrs['jid'], 'bob@example.com');
      expect(aAskItem.attrs['subscription'], 'none');
      expect(aAskItem.attrs['ask'], 'subscribe');

      // Step 2: Bob accepts.
      await bob.send(
        Element('presence', {'type': 'subscribed', 'to': 'alice@example.com'}),
      );

      // Alice sees: roster push with B=to (ask cleared), then subscribed.
      final aPush = await aliceToPush;
      final aItem = aPush.getChild('query', nsRoster)!.getChild('item')!;
      expect(aItem.attrs['jid'], 'bob@example.com');
      expect(aItem.attrs['subscription'], 'to');
      expect(aItem.attrs['ask'], isNull);

      final aSub = await aliceSubscribed;
      expect(aSub.attrs['from'], 'bob@example.com');

      // Bob sees: roster push with A=from.
      final bPush = await bobRosterPush;
      final bItem = bPush.getChild('query', nsRoster)!.getChild('item')!;
      expect(bItem.attrs['jid'], 'alice@example.com');
      expect(bItem.attrs['subscription'], 'from');

      // Server roster store reflects the same.
      final aRoster = server.rosterStore.get('alice@example.com');
      expect(aRoster.length, 1);
      expect(aRoster.single.subscription, Subscription.to);
      expect(aRoster.single.askSubscribe, isFalse);

      final bRoster = server.rosterStore.get('bob@example.com');
      expect(bRoster.length, 1);
      expect(bRoster.single.subscription, Subscription.from);
    });

    test(
      "initial presence is delivered to contacts subscribed to us",
      () async {
        // Alice authorizes Bob to see her presence (Alice's roster: Bob=from).
        // Bob is subscribed to Alice (Bob's roster: Alice=to).
        server.rosterStore.put(
          'alice@example.com',
          RosterItem(
            jid: parseJid('bob@example.com'),
            subscription: Subscription.from,
          ),
        );
        server.rosterStore.put(
          'bob@example.com',
          RosterItem(
            jid: parseJid('alice@example.com'),
            subscription: Subscription.to,
          ),
        );

        final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');
        final alice = await _bind('alice@example.com', 'secret', resource: 'a');

        // Bob should see Alice's broadcast presence.
        final bobGets = _firstStanza(
          bob,
          (e) =>
              e.name == 'presence' &&
              e.attrs['from'] == 'alice@example.com/a' &&
              e.attrs['type'] == null,
        );

        await alice.send(Element('presence')..c('show').t('chat'));

        final p = await bobGets;
        expect(p.getChildText('show'), 'chat');
      },
    );

    test(
      "presence probe-on-online delivers contacts' cached presence",
      () async {
        // Mutual subscription seeded.
        server.rosterStore.put(
          'alice@example.com',
          RosterItem(
            jid: parseJid('bob@example.com'),
            subscription: Subscription.both,
          ),
        );
        server.rosterStore.put(
          'bob@example.com',
          RosterItem(
            jid: parseJid('alice@example.com'),
            subscription: Subscription.both,
          ),
        );

        // Bob comes online first and broadcasts presence.
        final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');
        await bob.send(Element('presence')..c('status').t('here'));
        // Give the server a moment to record _lastPresence.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Alice comes online. After her initial presence the server should
        // deliver Bob's cached presence to her.
        final alice = await _bind('alice@example.com', 'secret', resource: 'a');

        final aliceGetsBob = _firstStanza(
          alice,
          (e) =>
              e.name == 'presence' &&
              e.attrs['from']?.startsWith('bob@example.com/') == true,
        );

        await alice.send(Element('presence'));

        final p = await aliceGetsBob;
        expect(p.attrs['to'], 'alice@example.com/a');
        expect(p.getChildText('status'), 'here');
      },
    );

    test('session end broadcasts unavailable to from/both contacts', () async {
      // Alice has Bob with from (Alice authorized Bob to see her presence).
      server.rosterStore.put(
        'alice@example.com',
        RosterItem(
          jid: parseJid('bob@example.com'),
          subscription: Subscription.from,
        ),
      );
      server.rosterStore.put(
        'bob@example.com',
        RosterItem(
          jid: parseJid('alice@example.com'),
          subscription: Subscription.to,
        ),
      );

      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');
      final alice = await _bind('alice@example.com', 'secret', resource: 'a');

      // Alice broadcasts available presence so server records it.
      await alice.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Bob waits for Alice's unavailable.
      final bobGets = _firstStanza(
        bob,
        (e) =>
            e.name == 'presence' &&
            e.attrs['type'] == 'unavailable' &&
            e.attrs['from']?.startsWith('alice@example.com/') == true,
      );

      // Disconnect Alice gracefully.
      await alice.stop(timeout: const Duration(milliseconds: 200));

      final p = await bobGets;
      expect(p.attrs['from'], 'alice@example.com/a');
    });

    test('unsubscribe collapses both/to and both/from rosters', () async {
      // Seed mutual.
      server.rosterStore.put(
        'alice@example.com',
        RosterItem(
          jid: parseJid('bob@example.com'),
          subscription: Subscription.both,
        ),
      );
      server.rosterStore.put(
        'bob@example.com',
        RosterItem(
          jid: parseJid('alice@example.com'),
          subscription: Subscription.both,
        ),
      );

      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');

      final alicePushed = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null,
      );
      final bobPushed = _firstStanza(
        bob,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null,
      );

      await alice.send(
        Element('presence', {'type': 'unsubscribe', 'to': 'bob@example.com'}),
      );

      final aPush = await alicePushed;
      final aItem = aPush.getChild('query', nsRoster)!.getChild('item')!;
      expect(aItem.attrs['subscription'], 'from'); // both → from

      final bPush = await bobPushed;
      final bItem = bPush.getChild('query', nsRoster)!.getChild('item')!;
      expect(bItem.attrs['subscription'], 'to'); // both → to
    });

    test('subscribe to non-contact pushes ask=subscribe to requester',
        () async {
      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final aliceAskPush = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            (e.getChild('query', nsRoster)?.getChild('item')?.attrs['ask']) ==
                'subscribe',
      );
      await alice.send(
        Element('presence', {'type': 'subscribe', 'to': 'bob@example.com'}),
      );
      final push = await aliceAskPush;
      final item = push.getChild('query', nsRoster)!.getChild('item')!;
      expect(item.attrs['jid'], 'bob@example.com');
      expect(item.attrs['subscription'], 'none');
      expect(item.attrs['ask'], 'subscribe');

      final stored = server.rosterStore.getItem(
        'alice@example.com',
        'bob@example.com',
      )!;
      expect(stored.askSubscribe, isTrue);
    });

    test('unsubscribed clears ask=subscribe on requester roster', () async {
      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');

      // 1. Alice subscribes -> sets ask=subscribe. Register listeners FIRST
      // because the server emits eagerly and we'd otherwise miss the push.
      final bobGotSub = _firstStanza(
        bob,
        (e) => e.name == 'presence' && e.attrs['type'] == 'subscribe',
      );
      final aliceAskPush = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            (e.getChild('query', nsRoster)?.getChild('item')?.attrs['ask']) ==
                'subscribe',
      );
      // 2. Listener for the cleared push goes before we trigger the action
      // that produces it as well.
      final aliceClearPush = _firstStanza(
        alice,
        (e) =>
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('query', nsRoster) != null &&
            e.getChild('query', nsRoster)!.getChild('item') != null &&
            e.getChild('query', nsRoster)!.getChild('item')!.attrs['ask'] ==
                null &&
            e.getChild('query', nsRoster)!.getChild('item')!.attrs['jid'] ==
                'bob@example.com',
      );

      await alice.send(
        Element('presence', {'type': 'subscribe', 'to': 'bob@example.com'}),
      );
      await bobGotSub;
      await aliceAskPush;

      // 3. Bob denies with unsubscribed.
      await bob.send(
        Element('presence', {
          'type': 'unsubscribed',
          'to': 'alice@example.com',
        }),
      );
      final push = await aliceClearPush;
      final item = push.getChild('query', nsRoster)!.getChild('item')!;
      expect(item.attrs['subscription'], 'none');
      expect(item.attrs['ask'], isNull);

      final stored = server.rosterStore.getItem(
        'alice@example.com',
        'bob@example.com',
      )!;
      expect(stored.askSubscribe, isFalse);
    });

    test(
      'probe from subscribed contact yields available presence from each '
      'resource',
      () async {
        // Pre-seed the roster so the server treats them as already
        // mutually subscribed (skip the subscribe/subscribed dance).
        server.rosterStore.put(
          'alice@example.com',
          RosterItem(
            jid: parseJid('bob@example.com'),
            subscription: Subscription.both,
          ),
        );
        server.rosterStore.put(
          'bob@example.com',
          RosterItem(
            jid: parseJid('alice@example.com'),
            subscription: Subscription.both,
          ),
        );

        final alice = await _bind('alice@example.com', 'secret', resource: 'a');
        final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');

        // Each goes online with initial presence.
        await alice.send(Element('presence'));
        await bob.send(Element('presence'));

        // Wait for alice to see bob's available presence (so we know the
        // session online + presence cache are populated).
        await _firstStanza(
          alice,
          (e) =>
              e.name == 'presence' &&
              e.attrs['type'] == null &&
              (e.attrs['from'] ?? '').startsWith('bob@example.com/'),
        );

        // Bob probes alice (intentionally directed at bare JID).
        final bobGotProbeReply = _firstStanza(
          bob,
          (e) =>
              e.name == 'presence' &&
              e.attrs['type'] == null &&
              (e.attrs['from'] ?? '').startsWith('alice@example.com/'),
          timeout: const Duration(seconds: 3),
        );
        await bob.send(
          Element('presence', {
            'type': 'probe',
            'to': 'alice@example.com',
          }),
        );
        final reply = await bobGotProbeReply;
        expect(reply.attrs['from'], 'alice@example.com/a');
        expect(reply.attrs['to'], startsWith('bob@example.com/'));
      },
    );

    test('probe from non-subscribed prober replies with type=unsubscribed',
        () async {
      // Alice has Bob in roster but Bob does NOT have Alice. Bob probes alice.
      server.rosterStore.put(
        'alice@example.com',
        RosterItem(
          jid: parseJid('bob@example.com'),
          subscription: Subscription.none,
        ),
      );

      final alice = await _bind('alice@example.com', 'secret', resource: 'a');
      final bob = await _bind('bob@example.com', 'hunter2', resource: 'b');
      await alice.send(Element('presence'));

      final rejected = _firstStanza(
        bob,
        (e) =>
            e.name == 'presence' &&
            e.attrs['type'] == 'unsubscribed' &&
            e.attrs['from'] == 'alice@example.com',
      );
      await bob.send(
        Element('presence', {'type': 'probe', 'to': 'alice@example.com'}),
      );
      final r = await rejected;
      expect(r.attrs['type'], 'unsubscribed');
      expect(r.attrs['to'], startsWith('bob@example.com/'));
    });
  });
}
