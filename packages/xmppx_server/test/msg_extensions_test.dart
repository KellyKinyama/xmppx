import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server passthrough XEPs 0308 / 0333 / 0334', () {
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

    Future<Set<String?>> discoFeatures(Client c) async {
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await c.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      return reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
    }

    test('disco#info advertises LMC, chat markers, and hints', () async {
      final alice = await bind('alice@example.com', 'secret');
      final feats = await discoFeatures(alice);
      expect(feats, containsAll(<String>[nsLmc, nsChatMarkers, nsHints]));
    });

    test('LMC <replace/> passes through unchanged', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final inbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') != null) {
          inbox.add(e);
        }
      });

      final m =
          Element('message', {
              'to': 'bob@example.com',
              'type': 'chat',
              'id': 'msg-2',
            })
            ..c('body').t('hello!')
            ..c('replace', {'xmlns': nsLmc, 'id': 'msg-1'});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(inbox.length, 1);
      final replace = inbox.first.getChild('replace', nsLmc);
      expect(replace, isNotNull);
      expect(replace!.attrs['id'], 'msg-1');
    });

    test('chat marker <displayed/> passes through unchanged', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final inbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') {
          inbox.add(e);
        }
      });

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('displayed', {'xmlns': nsChatMarkers, 'id': 'msg-7'});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final marked = inbox
          .where((e) => e.getChild('displayed', nsChatMarkers) != null)
          .toList();
      expect(marked.length, 1);
      expect(
        marked.first.getChild('displayed', nsChatMarkers)!.attrs['id'],
        'msg-7',
      );
    });

    test('XEP-0334 <no-store/> hint passes through to recipient', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final inbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') inbox.add(e);
      });

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('body').t('ephemeral')
        ..c('no-store', {'xmlns': nsHints});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(inbox.length, 1);
      expect(inbox.first.getChild('no-store', nsHints), isNotNull);
    });
  });
}
