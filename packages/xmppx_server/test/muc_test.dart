import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

Future<Element> _firstStanza(
  Client c,
  bool Function(Element) test, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final got = Completer<Element>();
  c.events.on('stanza', (Object? e, [Object? _]) {
    if (e is Element && test(e) && !got.isCompleted) {
      got.complete(e);
    }
  });
  return got.future.timeout(timeout);
}

void main() {
  group('xmppx_server MUC (XEP-0045)', () {
    late Server server;
    const conf = 'conference.example.com';

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
        mucService: MucService(host: conf),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(String jid, String pw, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('first joiner gets self-presence with status 110', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final selfPres = _firstStanza(alice, (e) {
        return e.name == 'presence' && e.attrs['from'] == 'lobby@$conf/Alice';
      });
      await alice.send(
        Element('presence', {'to': 'lobby@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await selfPres;
      final x = p.getChild('x', nsMucUser);
      expect(x, isNotNull);
      final statuses = x!
          .getChildren('status')
          .map((s) => s.attrs['code'])
          .toSet();
      expect(statuses, contains('110'));
      expect(server.mucService!.roomCount, 1);
    });

    test('second joiner sees first occupant and is seen by them', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await alice.send(
        Element('presence', {'to': 'room@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      // Give server a moment to register Alice in the room.
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bob = await _bind('bob@example.com', 'hunter2');

      // Bob expects two presence stanzas: one for Alice (existing occupant)
      // and one for himself (with status 110).
      final aliceForBob = _firstStanza(bob, (e) {
        return e.name == 'presence' && e.attrs['from'] == 'room@$conf/Alice';
      });

      // Alice expects to see Bob arrive.
      final bobForAlice = _firstStanza(alice, (e) {
        return e.name == 'presence' && e.attrs['from'] == 'room@$conf/Bob';
      });

      await bob.send(
        Element('presence', {'to': 'room@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );

      final p1 = await aliceForBob;
      expect(p1.getChild('x', nsMucUser), isNotNull);
      final p2 = await bobForAlice;
      expect(p2.getChild('x', nsMucUser), isNotNull);
    });

    test('groupchat message is broadcast to all occupants', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');
      await alice.send(
        Element('presence', {'to': 'chat@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await bob.send(
        Element('presence', {'to': 'chat@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final bobGets = _firstStanza(bob, (e) {
        return e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChildText('body') == 'hello room';
      });
      final aliceGets = _firstStanza(alice, (e) {
        return e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChildText('body') == 'hello room';
      });

      final msg = Element('message', {'to': 'chat@$conf', 'type': 'groupchat'});
      msg.c('body').t('hello room');
      await alice.send(msg);

      final mb = await bobGets;
      expect(mb.attrs['from'], 'chat@$conf/Alice');
      final ma = await aliceGets;
      expect(ma.attrs['from'], 'chat@$conf/Alice');
    });

    test('nick collision returns conflict error', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');
      await alice.send(
        Element('presence', {'to': 'club@$conf/Same'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final err = _firstStanza(bob, (e) {
        return e.name == 'presence' && e.attrs['type'] == 'error';
      });
      await bob.send(
        Element('presence', {'to': 'club@$conf/Same'})
          ..c('x', {'xmlns': nsMuc}),
      );
      final p = await err;
      expect(p.getChild('error'), isNotNull);
      expect(p.getChild('error')!.getChild('conflict'), isNotNull);
    });

    test('unavailable presence removes occupant and notifies others', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');
      await alice.send(
        Element('presence', {'to': 'cafe@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await bob.send(
        Element('presence', {'to': 'cafe@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final aliceSeesBobLeave = _firstStanza(alice, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'cafe@$conf/Bob' &&
            e.attrs['type'] == 'unavailable';
      });
      await bob.send(
        Element('presence', {'to': 'cafe@$conf/Bob', 'type': 'unavailable'}),
      );
      final p = await aliceSeesBobLeave;
      final item = p.getChild('x', nsMucUser)?.getChild('item');
      expect(item?.attrs['role'], 'none');
    });

    test('XEP-0421 occupant-id stamped on presence and groupchat', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');

      final bobSeesAlice = _firstStanza(bob, (e) {
        return e.name == 'presence' && e.attrs['from'] == 'oid@$conf/Alice';
      });
      final aliceSeesBob = _firstStanza(alice, (e) {
        return e.name == 'presence' && e.attrs['from'] == 'oid@$conf/Bob';
      });

      await alice.send(
        Element('presence', {'to': 'oid@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await bob.send(
        Element('presence', {'to': 'oid@$conf/Bob'})..c('x', {'xmlns': nsMuc}),
      );

      final pAlice = await bobSeesAlice;
      final pBob = await aliceSeesBob;
      final aliceOid = pAlice.getChild('occupant-id', nsOccupantId);
      final bobOid = pBob.getChild('occupant-id', nsOccupantId);
      expect(aliceOid, isNotNull);
      expect(bobOid, isNotNull);
      expect(aliceOid!.attrs['id'], isNotEmpty);
      expect(bobOid!.attrs['id'], isNotEmpty);
      expect(aliceOid.attrs['id'], isNot(equals(bobOid.attrs['id'])));

      // Groupchat message carries sender's occupant-id.
      final aliceGetsMsg = _firstStanza(alice, (e) {
        return e.name == 'message' &&
            e.attrs['type'] == 'groupchat' &&
            e.getChildText('body') == 'oid-hi';
      });
      await bob.send(
        Element('message', {'to': 'oid@$conf', 'type': 'groupchat'})
          ..c('body').t('oid-hi'),
      );
      final m = await aliceGetsMsg;
      final mOid = m.getChild('occupant-id', nsOccupantId);
      expect(mOid, isNotNull);
      expect(mOid!.attrs['id'], bobOid.attrs['id']);

      // Unavailable presence still stamped.
      final aliceSeesBobLeave = _firstStanza(alice, (e) {
        return e.name == 'presence' &&
            e.attrs['from'] == 'oid@$conf/Bob' &&
            e.attrs['type'] == 'unavailable';
      });
      await bob.send(
        Element('presence', {'to': 'oid@$conf/Bob', 'type': 'unavailable'}),
      );
      final pLeave = await aliceSeesBobLeave;
      final leaveOid = pLeave.getChild('occupant-id', nsOccupantId);
      expect(leaveOid, isNotNull);
      expect(leaveOid!.attrs['id'], bobOid.attrs['id']);
    });

    test('XEP-0410 self-ping returns result when joined', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await alice.send(
        Element('presence', {'to': 'sp@$conf/Alice'})..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final reply = await alice.iqCaller
          .request(
            Element('iq', {'type': 'get', 'to': 'sp@$conf/Alice'})
              ..c('ping', {'xmlns': nsPing}),
          )
          .timeout(const Duration(seconds: 3));
      expect(reply.attrs['type'], 'result');
      expect(reply.attrs['from'], 'sp@$conf/Alice');
    });

    test('XEP-0410 self-ping with wrong nick returns not-acceptable', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await alice.send(
        Element('presence', {'to': 'sp2@$conf/Alice'})
          ..c('x', {'xmlns': nsMuc}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      await expectLater(
        alice.iqCaller.request(
          Element('iq', {'type': 'get', 'to': 'sp2@$conf/Wrong'})
            ..c('ping', {'xmlns': nsPing}),
        ),
        throwsA(anything),
      );
    });

    test('XEP-0410 self-ping when not joined returns not-acceptable', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await expectLater(
        alice.iqCaller.request(
          Element('iq', {'type': 'get', 'to': 'sp3@$conf/Alice'})
            ..c('ping', {'xmlns': nsPing}),
        ),
        throwsA(anything),
      );
    });
  });
}
