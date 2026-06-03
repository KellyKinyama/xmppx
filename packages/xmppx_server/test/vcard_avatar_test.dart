import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void _both(Server server, String a, String b) {
  server.rosterStore.put(
    a,
    RosterItem(jid: parseJid(b), subscription: Subscription.both),
  );
  server.rosterStore.put(
    b,
    RosterItem(jid: parseJid(a), subscription: Subscription.both),
  );
}

void main() {
  group('xmppx_server XEP-0153 vCard-Based Avatars', () {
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

    Future<Element> waitPresenceFrom(Client c, String fromBare) {
      final got = Completer<Element>();
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == null &&
            (e.attrs['from'] ?? '').startsWith(fromBare) &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      return got.future.timeout(const Duration(seconds: 3));
    }

    test('disco#info advertises vcard-temp:x:update', () async {
      final alice = await bind('alice@example.com', 'secret');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(feats, contains(nsVCardUpdate));
    });

    test('presence with no stored photo carries empty <photo/>', () async {
      _both(server, 'alice@example.com', 'bob@example.com');
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');
      final fut = waitPresenceFrom(bob, 'alice@example.com');
      await alice.send(Element('presence'));
      final p = await fut;
      final x = p.getChild('x', nsVCardUpdate);
      expect(x, isNotNull);
      final photo = x!.getChild('photo');
      expect(photo, isNotNull);
      expect(photo!.text, '');
    });

    test(
      'presence carries sha1 hex of PHOTO/BINVAL when vCard stored',
      () async {
        _both(server, 'alice@example.com', 'bob@example.com');
        final alice = await bind('alice@example.com', 'secret');
        final bob = await bind('bob@example.com', 'hunter2');

        final bytes = List<int>.generate(32, (i) => i);
        final b64 = base64.encode(bytes);
        final expected = sha1.convert(bytes).toString();

        final setIq = Element('iq', {'type': 'set'})
          ..c('vCard', {'xmlns': nsVCard}).c('PHOTO').c('TYPE').t('image/png');
        // append BINVAL sibling
        setIq.getChild('vCard', nsVCard)!.getChild('PHOTO')!.c('BINVAL').t(b64);
        await alice.iqCaller.request(setIq);

        final fut = waitPresenceFrom(bob, 'alice@example.com');
        await alice.send(Element('presence'));
        final p = await fut;
        final x = p.getChild('x', nsVCardUpdate);
        expect(x, isNotNull);
        expect(x!.getChildText('photo'), expected);
      },
    );

    test('client-supplied <x vcard-temp:x:update> is preserved', () async {
      _both(server, 'alice@example.com', 'bob@example.com');
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');
      final fut = waitPresenceFrom(bob, 'alice@example.com');
      final pres = Element('presence')
        ..c('x', {'xmlns': nsVCardUpdate}).c('photo').t('deadbeef');
      await alice.send(pres);
      final p = await fut;
      final xs = p
          .getChildren('x')
          .whereType<Element>()
          .where((e) => e.attrs['xmlns'] == nsVCardUpdate)
          .toList();
      expect(xs, hasLength(1));
      expect(xs.first.getChildText('photo'), 'deadbeef');
    });
  });
}
