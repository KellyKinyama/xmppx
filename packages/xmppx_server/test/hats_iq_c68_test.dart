import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0317 Hats — IQ-driven assignment', () {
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

    Future<Client> join(Client c, String roomFullJid) async {
      await c.send(
        Element('presence', {'to': roomFullJid})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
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

    Element addHatsIq(String room, String userJid,
        List<({String uri, String? title})> hats) {
      final iq = Element('iq', {'type': 'set', 'to': room});
      final h = iq.c('hats', {'xmlns': nsHats});
      final user = h.c('addhats').c('user', {'jid': userJid});
      for (final hat in hats) {
        user.c('hat', {
          'uri': hat.uri,
          if (hat.title != null) 'title': hat.title!,
        });
      }
      return iq;
    }

    Element removeHatsIq(String room, String userJid, List<String> uris) {
      final iq = Element('iq', {'type': 'set', 'to': room});
      final h = iq.c('hats', {'xmlns': nsHats});
      final user = h.c('removehats').c('user', {'jid': userJid});
      for (final uri in uris) {
        user.c('hat', {'uri': uri});
      }
      return iq;
    }

    test('room owner adds hats; subsequent presence carries them', () async {
      final alice = await bind('alice@example.com');
      await join(alice, 'r@$conf/Alice');
      final bob = await bind('bob@example.com');

      // Capture Bob's first sight of Alice's presence after he joins.
      final firstView = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$conf/Alice' &&
            !firstView.isCompleted) {
          firstView.complete(e);
        }
      });

      // Alice (owner of the just-created room) grants herself a hat.
      final r = await alice.iqCaller.request(
        addHatsIq('r@$conf', 'alice@example.com', const [
          (uri: 'urn:example:hats:teacher', title: 'Teacher'),
        ]),
      );
      expect(r.attrs['type'], 'result');

      // Capture the re-broadcast presence Alice receives for herself
      // after the IQ result is processed.
      final aliceUpdated = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$conf/Alice' &&
            !aliceUpdated.isCompleted) {
          final hats = e.getChild('hats', nsHats);
          if (hats != null) aliceUpdated.complete(e);
        }
      });

      final p = await aliceUpdated.future
          .timeout(const Duration(seconds: 3));
      final entries =
          p.getChild('hats', nsHats)!.getChildren('hat').whereType<Element>();
      expect(entries.map((e) => e.attrs['uri']),
          contains('urn:example:hats:teacher'));

      // Bob joins after the hat was granted and sees it on Alice's
      // pre-existing-occupant presence.
      await join(bob, 'r@$conf/Bob');
      final bp =
          await firstView.future.timeout(const Duration(seconds: 3));
      final bobEntries =
          bp.getChild('hats', nsHats)!.getChildren('hat').whereType<Element>();
      expect(bobEntries.map((e) => e.attrs['uri']),
          contains('urn:example:hats:teacher'));
    });

    test('a non-owner is forbidden from assigning hats', () async {
      final alice = await bind('alice@example.com');
      await join(alice, 'r@$conf/Alice');
      final bob = await bind('bob@example.com');
      await join(bob, 'r@$conf/Bob');

      await expectLater(
        bob.iqCaller.request(addHatsIq(
          'r@$conf',
          'alice@example.com',
          const [(uri: 'urn:example:hats:teacher', title: null)],
        )),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'forbidden',
          ),
        ),
      );
    });

    test('removehats with one <hat/> removes only that uri; '
        'an empty <user/> wipes all hats for that user', () async {
      final alice = await bind('alice@example.com');
      await join(alice, 'r@$conf/Alice');

      // Add two hats.
      await alice.iqCaller.request(addHatsIq(
        'r@$conf',
        'alice@example.com',
        const [
          (uri: 'urn:example:hats:teacher', title: 'Teacher'),
          (uri: 'urn:example:hats:admin', title: null),
        ],
      ));

      // Remove only :teacher.
      await alice.iqCaller.request(
        removeHatsIq('r@$conf', 'alice@example.com',
            const ['urn:example:hats:teacher']),
      );

      // The next re-broadcast we capture should list :admin only.
      final got = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$conf/Alice' &&
            !got.isCompleted) {
          final hats = e.getChild('hats', nsHats);
          if (hats != null) {
            final uris = hats
                .getChildren('hat')
                .whereType<Element>()
                .map((x) => x.attrs['uri'])
                .toSet();
            if (uris.length == 1 && uris.contains('urn:example:hats:admin')) {
              got.complete(e);
            }
          }
        }
      });
      // Trigger another broadcast by re-adding a no-op (this also
      // tests idempotent add).
      await alice.iqCaller.request(addHatsIq(
        'r@$conf',
        'alice@example.com',
        const [(uri: 'urn:example:hats:admin', title: null)],
      ));
      final p = await got.future.timeout(const Duration(seconds: 3));
      final uris = p
          .getChild('hats', nsHats)!
          .getChildren('hat')
          .whereType<Element>()
          .map((e) => e.attrs['uri'])
          .toSet();
      expect(uris, equals({'urn:example:hats:admin'}));

      // Now wipe everything with empty <user/>.
      final wipeIq = Element('iq', {'type': 'set', 'to': 'r@$conf'});
      wipeIq
          .c('hats', {'xmlns': nsHats})
          .c('removehats')
          .c('user', {'jid': 'alice@example.com'});
      await alice.iqCaller.request(wipeIq);

      // After wipe, re-add then ensure presence has no hats child.
      final cleared = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from'] == 'r@$conf/Alice' &&
            !cleared.isCompleted) {
          if (e.getChild('hats', nsHats) == null) cleared.complete(e);
        }
      });
      // Trigger a fresh broadcast by adding then immediately removing.
      await alice.iqCaller.request(addHatsIq(
        'r@$conf',
        'alice@example.com',
        const [(uri: 'urn:example:hats:visitor', title: null)],
      ));
      await alice.iqCaller.request(removeHatsIq(
        'r@$conf',
        'alice@example.com',
        const ['urn:example:hats:visitor'],
      ));
      await cleared.future.timeout(const Duration(seconds: 3));
    });

    test('hats:0 IQ without addhats or removehats is bad-request', () async {
      final alice = await bind('alice@example.com');
      await join(alice, 'r@$conf/Alice');

      final iq = Element('iq', {'type': 'set', 'to': 'r@$conf'})
        ..c('hats', {'xmlns': nsHats});
      await expectLater(
        alice.iqCaller.request(iq),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('hats:0 IQ to an unknown room is item-not-found', () async {
      final alice = await bind('alice@example.com');

      await expectLater(
        alice.iqCaller.request(addHatsIq(
          'no-such@$conf',
          'alice@example.com',
          const [(uri: 'urn:example:hats:x', title: null)],
        )),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'item-not-found',
          ),
        ),
      );
    });
  });
}
