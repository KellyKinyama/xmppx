import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server MUC invitations (XEP-0045 §7.8 + XEP-0249)', () {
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

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('mediated invite reaches invitee with both #user and x:conference '
        'payloads', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['from'] == 'r@$conf' &&
            e.getChild('x', nsMucUser)?.getChild('invite') != null &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final invite = Element('message', {'to': 'r@$conf'});
      invite
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'})
          .c('reason')
          .t('join us');
      await alice.send(invite);

      final m = await got.future.timeout(const Duration(seconds: 3));
      final inv = m.getChild('x', nsMucUser)!.getChild('invite')!;
      expect(inv.attrs['from'], 'alice@example.com');
      expect(inv.getChildText('reason'), 'join us');

      // XEP-0249 courtesy direct-invite hint appended.
      final xc = m
          .getChildren('x')
          .whereType<Element>()
          .firstWhere((x) => x.getNS() == nsXConference);
      expect(xc.attrs['jid'], 'r@$conf');
      expect(xc.attrs['reason'], 'join us');
    });

    test('direct XEP-0249 invite from peer to peer round-trips via plain '
        'message routing', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('x', nsXConference) != null &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final direct = Element('message', {'to': 'bob@example.com'});
      direct.c('x', {
        'xmlns': nsXConference,
        'jid': 'r@$conf',
        'reason': 'pop over',
      });
      await alice.send(direct);

      final m = await got.future.timeout(const Duration(seconds: 3));
      final x = m.getChild('x', nsXConference)!;
      expect(x.attrs['jid'], 'r@$conf');
      expect(x.attrs['reason'], 'pop over');
    });

    test('mediated invite from a non-occupant is bounced not-acceptable',
        () async {
      final alice = await bind('alice@example.com');
      // Create the room first via bob.
      final bob = await bind('bob@example.com');
      await bob.send(
        Element('presence', {'to': 'r@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final bounced = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['type'] == 'error' &&
            !bounced.isCompleted) {
          bounced.complete(e);
        }
      });
      final bad = Element('message', {'to': 'r@$conf'});
      bad
          .c('x', {'xmlns': nsMucUser})
          .c('invite', {'to': 'bob@example.com'});
      await alice.send(bad);

      final err = await bounced.future.timeout(const Duration(seconds: 3));
      expect(err.getChild('error')!.getChild('not-acceptable'), isNotNull);
    });
  });
}
