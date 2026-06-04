import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0379 pre-auth roster subscription (C94)', () {
    late Server server;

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
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('iq set <query xmlns=urn:xmpp:pars:0/> mints a token', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'set'});
      iq.c('query', {'xmlns': nsPars});
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', nsPars);
      expect(q, isNotNull);
      final tok = q!.attrs['token'];
      expect(tok, isNotNull);
      expect(tok!.length, greaterThanOrEqualTo(16));
    });

    test(
        'subscribe with valid <preauth/> token is auto-approved by '
        'contact server; requester receives subscribed', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');

      // Alice mints a token via her own server.
      final mint = Element('iq', {'type': 'set'});
      mint.c('query', {'xmlns': nsPars});
      final mintResp = await alice.iqCaller.request(mint);
      final tok = mintResp.getChild('query', nsPars)!.attrs['token']!;

      // Bob sends a subscribe presence with the preauth token.
      final subscribed = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribed' &&
            (e.attrs['from'] ?? '').startsWith('alice@example.com') &&
            !subscribed.isCompleted) {
          subscribed.complete(e);
        }
      });

      final pres = Element('presence', {
        'to': 'alice@example.com',
        'type': 'subscribe',
      });
      pres.c('preauth', {'xmlns': nsPars, 'token': tok});
      await bob.send(pres);

      final got = await subscribed.future
          .timeout(const Duration(seconds: 3));
      expect(got.attrs['from'], 'alice@example.com');
    });

    test('subscribe with an unknown preauth token is NOT auto-approved',
        () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');

      var aliceSeenSubscribe = false;
      alice.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribe') {
          aliceSeenSubscribe = true;
        }
      });
      var bobSubscribed = false;
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribed') {
          bobSubscribed = true;
        }
      });

      final pres = Element('presence', {
        'to': 'alice@example.com',
        'type': 'subscribe',
      });
      pres.c('preauth', {'xmlns': nsPars, 'token': 'deadbeef'});
      await bob.send(pres);

      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(aliceSeenSubscribe, isTrue,
          reason: 'normal subscribe routing must still happen');
      expect(bobSubscribed, isFalse,
          reason: 'invalid token must not trigger auto-approve');
    });

    test('preauth token is one-shot: a second use is ignored', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');

      // Mint.
      final mint = Element('iq', {'type': 'set'});
      mint.c('query', {'xmlns': nsPars});
      final tok = (await alice.iqCaller.request(mint))
          .getChild('query', nsPars)!
          .attrs['token']!;

      // First use: succeeds.
      final firstSubscribed = Completer<void>();
      void onBobFirst(Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribed' &&
            !firstSubscribed.isCompleted) {
          firstSubscribed.complete();
        }
      }

      bob.connection.events.on('element', onBobFirst);
      final p1 = Element('presence',
          {'to': 'alice@example.com', 'type': 'subscribe'});
      p1.c('preauth', {'xmlns': nsPars, 'token': tok});
      await bob.send(p1);
      await firstSubscribed.future.timeout(const Duration(seconds: 3));

      // Tear down and re-bind bob to clear any incidental state.
      await bob.stop(timeout: const Duration(milliseconds: 500));
      final bob2 = await bind('bob@example.com');

      // First unsubscribe so we're back to no-subscription, then try
      // the same token again.
      final unsub = Element('presence',
          {'to': 'alice@example.com', 'type': 'unsubscribe'});
      await bob2.send(unsub);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      var gotSecond = false;
      bob2.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribed') {
          gotSecond = true;
        }
      });
      final p2 = Element('presence',
          {'to': 'alice@example.com', 'type': 'subscribe'});
      p2.c('preauth', {'xmlns': nsPars, 'token': tok});
      await bob2.send(p2);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(gotSecond, isFalse);
    });
  });
}
