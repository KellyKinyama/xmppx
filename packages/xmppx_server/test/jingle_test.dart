import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0166 Jingle (iq passthrough)', () {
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

    test('disco#info advertises all Jingle namespaces', () async {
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
      expect(
        feats,
        containsAll(<String>[
          nsJingle,
          nsJingleFt,
          nsJingleRtp,
          nsJingleIceUdp,
          nsJingleS5b,
          nsJingleIbb,
        ]),
      );
    });

    test('jingle session-initiate iq routes from alice to bob', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'iq' &&
            e.getChild('jingle', nsJingle) != null &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      // Address bob's bare JID so any of bob's resources receives the iq.
      final iq = Element('iq', {
        'type': 'set',
        'to': 'bob@example.com',
        'id': 'jng-1',
      });
      final j = iq.c('jingle', {
        'xmlns': nsJingle,
        'action': 'session-initiate',
        'initiator': 'alice@example.com',
        'sid': 'a73sjjvkla37jfea',
      });
      final content = j.c('content', {
        'creator': 'initiator',
        'name': 'a-file',
      });
      content
          .c('description', {'xmlns': nsJingleFt})
          .c('file')
          .c('name')
          .t('hello.txt');
      content.c('transport', {'xmlns': nsJingleIbb, 'block-size': '4096'});
      await alice.send(iq);

      final r = await got.future.timeout(const Duration(seconds: 3));
      expect(r.attrs['type'], 'set');
      expect(r.attrs['from']?.startsWith('alice@example.com'), isTrue);
      final jng = r.getChild('jingle', nsJingle)!;
      expect(jng.attrs['action'], 'session-initiate');
      expect(jng.attrs['sid'], 'a73sjjvkla37jfea');
      final desc = jng.getChild('content')!.getChild('description', nsJingleFt);
      expect(desc, isNotNull);
      expect(
        jng.getChild('content')!.getChild('transport', nsJingleIbb),
        isNotNull,
      );
    });

    test('jingle iq result routes back to initiator', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      // Bob auto-acks any incoming jingle iq with a result.
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'iq' &&
            e.attrs['type'] == 'set' &&
            e.getChild('jingle', nsJingle) != null) {
          final reply = Element('iq', {
            'type': 'result',
            'to': e.attrs['from']!,
            'id': e.attrs['id']!,
          });
          bob.send(reply);
        }
      });

      final iq = Element('iq', {'type': 'set', 'to': 'bob@example.com'})
        ..c('jingle', {
          'xmlns': nsJingle,
          'action': 'session-terminate',
          'sid': 'a73sjjvkla37jfea',
        }).c('reason').c('success');

      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      expect(reply.attrs['type'], 'result');
      expect(reply.attrs['from']?.startsWith('bob@example.com'), isTrue);
    });
  });
}
