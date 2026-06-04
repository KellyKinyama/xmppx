import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server PEP payload nodes (XEP-0107/0108/0118/0080)', () {
    late Server server;

    Future<Client> bind(String jid, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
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
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element publish(String node, Element payload, {String itemId = 'current'}) {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': node})
          .c('item', {'id': itemId})
          .appendChild(payload);
      return iq;
    }

    test('server disco advertises user-mood/activity/tune/geoloc +notify',
        () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var'])
          .toSet();
      expect(feats, containsAll([
        nsUserMood, '$nsUserMood+notify',
        nsUserActivity, '$nsUserActivity+notify',
        nsUserTune, '$nsUserTune+notify',
        nsUserLocation, '$nsUserLocation+notify',
      ]));
    });

    test('publishing a valid mood round-trips through PEP', () async {
      final alice = await bind('alice@example.com');
      final mood = Element('mood', {'xmlns': nsUserMood})..c('happy');
      mood.c('text').t('feeling good');
      final r = await alice.iqCaller.request(publish(nsUserMood, mood));
      expect(r.attrs['type'], 'result');

      final items = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsUserMood);
      expect(items, hasLength(1));
      expect(items.first.payload.name, 'mood');
      expect(items.first.payload.getChild('happy'), isNotNull);
      expect(items.first.payload.getChildText('text'), 'feeling good');
    });

    test('publishing a wrong-name payload to mood node is bad-request',
        () async {
      final alice = await bind('alice@example.com');
      final bogus = Element('bogus', {'xmlns': nsUserMood});
      await expectLater(
        alice.iqCaller.request(publish(nsUserMood, bogus)),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('publishing a wrong-namespace payload to tune node is bad-request',
        () async {
      final alice = await bind('alice@example.com');
      final bad = Element('tune', {'xmlns': 'urn:bogus'});
      await expectLater(
        alice.iqCaller.request(publish(nsUserTune, bad)),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('geoloc publish + PEP +notify event to a subscribed contact',
        () async {
      // Make Bob a roster contact of Alice (both directions subscribed)
      // so PEP events broadcast to him.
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

      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      // Both must send initial presence so they're available routes.
      await alice.send(Element('presence'));
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 150));

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') {
          final event = e.getChild('event', nsPubsubEvent);
          if (event == null) return;
          final items = event.getChild('items');
          if (items?.attrs['node'] != nsUserLocation) return;
          if (!got.isCompleted) got.complete(e);
        }
      });

      final geoloc = Element('geoloc', {'xmlns': nsUserLocation});
      geoloc.c('lat').t('37.7749');
      geoloc.c('lon').t('-122.4194');
      final r = await alice.iqCaller.request(publish(nsUserLocation, geoloc));
      expect(r.attrs['type'], 'result');

      final msg = await got.future.timeout(const Duration(seconds: 3));
      final payload = msg
          .getChild('event', nsPubsubEvent)!
          .getChild('items')!
          .getChild('item')!
          .getChild('geoloc', nsUserLocation);
      expect(payload, isNotNull);
      expect(payload!.getChildText('lat'), '37.7749');
      expect(payload.getChildText('lon'), '-122.4194');
    });

    test('empty <activity/> payload is accepted (XEP-0163 clear-state)',
        () async {
      final alice = await bind('alice@example.com');
      // Set, then clear.
      final set = Element('activity', {'xmlns': nsUserActivity})
        ..c('relaxing').c('partying');
      await alice.iqCaller.request(publish(nsUserActivity, set));
      final clear = Element('activity', {'xmlns': nsUserActivity});
      final r = await alice.iqCaller.request(publish(nsUserActivity, clear));
      expect(r.attrs['type'], 'result');
      final items = server.pepStore
          .items(ownerBare: 'alice@example.com', node: nsUserActivity);
      expect(items, hasLength(1));
      expect(items.first.payload.childElements, isEmpty);
    });
  });
}
