import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0492 chat-notification-settings PEP node (C78)', () {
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

    Element publish(String node, Element payload, {String itemId = 'current'}) {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq
          .c('pubsub', {'xmlns': nsPubsub})
          .c('publish', {'node': node})
          .c('item', {'id': itemId})
          .appendChild(payload);
      return iq;
    }

    test('server disco advertises notification-settings + notify', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(feats, containsAll([
        nsNotificationSettings,
        '$nsNotificationSettings+notify',
      ]));
    });

    test('publishing valid <settings/> round-trips through PEP', () async {
      final alice = await bind('alice@example.com');
      final settings = Element('settings', {'xmlns': nsNotificationSettings});
      settings.c('mention').t('always');
      settings.c('reply').t('always');
      final r = await alice.iqCaller.request(
        publish(nsNotificationSettings, settings),
      );
      expect(r.attrs['type'], 'result');

      final items = server.pepStore.items(
        ownerBare: 'alice@example.com',
        node: nsNotificationSettings,
      );
      expect(items, hasLength(1));
      expect(items.first.payload.name, 'settings');
      expect(items.first.payload.getChildText('mention'), 'always');
    });

    test('wrong payload element name is rejected with bad-request', () async {
      final alice = await bind('alice@example.com');
      final bad = Element('bogus', {'xmlns': nsNotificationSettings});
      expect(
        () => alice.iqCaller.request(publish(nsNotificationSettings, bad)),
        throwsA(
          isA<StanzaError>().having((e) => e.condition, 'condition', 'bad-request'),
        ),
      );
    });
  });
}
