import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0490 Message Displayed Synchronization', () {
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
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element publishMds({
      required String itemId,
      Element? payload,
    }) {
      final iq = Element('iq', {'type': 'set'});
      final ps = iq.c('pubsub', {'xmlns': nsPubsub});
      final pub = ps.c('publish', {'node': nsMdsDisplayed});
      final item = pub.c('item', {'id': itemId});
      item.appendChild(
        payload ??
            (Element('displayed', {'xmlns': nsMdsDisplayed})
              ..c('stanza-id', {
                'xmlns': nsSid,
                'id': 'abc-123',
                'by': 'peer@example.org',
              })),
      );
      return iq;
    }

    test('disco advertises mds:displayed:0 and +notify', () async {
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
      expect(feats, containsAll(<String>{nsMdsDisplayed, '$nsMdsDisplayed+notify'}));
    });

    test('publish a well-formed displayed item is accepted '
        'and round-trips via PEP items get', () async {
      final alice = await bind('alice@example.com');
      final r = await alice.iqCaller.request(
        publishMds(itemId: 'peer@example.org'),
      );
      expect(r.attrs['type'], 'result');

      final items = server.pepStore.items(
        ownerBare: 'alice@example.com',
        node: nsMdsDisplayed,
      );
      expect(items, hasLength(1));
      expect(items.first.id, 'peer@example.org');
      final stanzaId =
          items.first.payload.getChild('stanza-id', nsSid)!;
      expect(stanzaId.attrs['id'], 'abc-123');
      expect(stanzaId.attrs['by'], 'peer@example.org');
    });

    test('non-displayed payload is rejected with bad-request', () async {
      final alice = await bind('alice@example.com');
      await expectLater(
        alice.iqCaller.request(
          publishMds(
            itemId: 'peer@example.org',
            payload: Element('foo', {'xmlns': nsMdsDisplayed}),
          ),
        ),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('displayed payload in wrong namespace is rejected', () async {
      final alice = await bind('alice@example.com');
      await expectLater(
        alice.iqCaller.request(
          publishMds(
            itemId: 'peer@example.org',
            payload: Element('displayed', {'xmlns': 'urn:bogus'})
              ..c('stanza-id',
                  {'xmlns': nsSid, 'id': 'x', 'by': 'peer@example.org'}),
          ),
        ),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('missing <stanza-id/> inside <displayed/> is rejected', () async {
      final alice = await bind('alice@example.com');
      await expectLater(
        alice.iqCaller.request(
          publishMds(
            itemId: 'peer@example.org',
            payload: Element('displayed', {'xmlns': nsMdsDisplayed}),
          ),
        ),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('non-JID item id is rejected', () async {
      final alice = await bind('alice@example.com');
      await expectLater(
        alice.iqCaller.request(publishMds(itemId: 'not-a-jid')),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('second publish with same item id replaces the read-up-to '
        'pointer for that conversation', () async {
      final alice = await bind('alice@example.com');
      await alice.iqCaller.request(publishMds(itemId: 'peer@example.org'));

      final iq2 = Element('iq', {'type': 'set'});
      final ps = iq2.c('pubsub', {'xmlns': nsPubsub});
      final pub = ps.c('publish', {'node': nsMdsDisplayed});
      pub
          .c('item', {'id': 'peer@example.org'})
          .c('displayed', {'xmlns': nsMdsDisplayed})
          .c('stanza-id',
              {'xmlns': nsSid, 'id': 'xyz-999', 'by': 'peer@example.org'});
      await alice.iqCaller.request(iq2);

      final items = server.pepStore.items(
        ownerBare: 'alice@example.com',
        node: nsMdsDisplayed,
      );
      expect(items, hasLength(1));
      expect(
        items.first.payload.getChild('stanza-id', nsSid)!.attrs['id'],
        'xyz-999',
      );
    });
  });
}
