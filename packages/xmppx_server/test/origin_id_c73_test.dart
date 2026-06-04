import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0359 origin-id preservation', () {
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

    test('1:1 chat preserves <origin-id/> on delivery', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body') != null &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      })..c('body').t('hi');
      m.c('origin-id', {'xmlns': nsSid, 'id': 'client-origin-1'});
      await alice.send(m);

      final delivered = await got.future.timeout(const Duration(seconds: 3));
      final oid = delivered.getChild('origin-id', nsSid);
      expect(oid, isNotNull);
      expect(oid!.attrs['id'], 'client-origin-1');
    });

    test('MUC groupchat reflection preserves <origin-id/> and other '
        'child payloads', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      await alice.send(
        Element('presence', {'to': 'r@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await bob.send(
        Element('presence', {'to': 'r@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChild('body') != null &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      final m = Element('message', {
        'to': 'r@$conf',
        'type': 'groupchat',
      })..c('body').t('hello room');
      m.c('origin-id', {'xmlns': nsSid, 'id': 'client-origin-muc-1'});
      m.c('reply', {'xmlns': nsReply, 'id': 'ref-msg-id'});
      m.c('reactions', {'xmlns': nsReactions, 'id': 'msg-1'});
      // Sender lies about occupant-id; server MUST strip + restamp.
      m.c('occupant-id', {'xmlns': nsOccupantId, 'id': 'forged-occupant'});
      await alice.send(m);

      final got2 = await got.future.timeout(const Duration(seconds: 3));
      expect(got2.getChild('origin-id', nsSid)?.attrs['id'],
          'client-origin-muc-1');
      expect(got2.getChild('reply', nsReply)?.attrs['id'], 'ref-msg-id');
      expect(got2.getChild('reactions', nsReactions), isNotNull);
      final occ = got2.getChild('occupant-id', nsOccupantId);
      expect(occ, isNotNull);
      expect(occ!.attrs['id'], isNot(equals('forged-occupant')));
    });
  });
}
