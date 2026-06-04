import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0334 hints audit', () {
    late Server server;

    Future<Client> bind(String jid, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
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

    test('<no-permanent-store/> skips MAM archiving but still delivers',
        () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      })..c('body').t('ephemeral');
      m.c('no-permanent-store', {'xmlns': nsHints});
      await alice.send(m);

      await got.future.timeout(const Duration(seconds: 3));
      expect(
        server.archive.query(ownerBare: 'alice@example.com'),
        isEmpty,
      );
      expect(
        server.archive.query(ownerBare: 'bob@example.com'),
        isEmpty,
      );
    });

    test('<no-store/> skips MAM and offline enqueue', () async {
      final alice = await bind('alice@example.com');
      // bob is OFFLINE.
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      })..c('body').t('secret');
      m.c('no-store', {'xmlns': nsHints});
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(
        server.archive.query(ownerBare: 'alice@example.com'),
        isEmpty,
      );
      expect(server.offlineStore.drain('bob@example.com'), isEmpty);
    });

    test('<store/> forces MAM archive for a body-less reaction', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');
      final reaction = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      });
      reaction
          .c('reactions', {'xmlns': nsReactions, 'id': 'msg-1'})
          .c('reaction')
          .t('👍');
      reaction.c('store', {'xmlns': nsHints});
      await alice.send(reaction);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final entries = server.archive.query(ownerBare: 'alice@example.com');
      expect(entries, hasLength(1));
      expect(
        entries.first.stanza.getChild('reactions', nsReactions),
        isNotNull,
      );
    });

    test('<no-copy/> blocks carbons to the sender\'s other resource',
        () async {
      final aPhone =
          await bind('alice@example.com', resource: 'phone');
      final aLaptop =
          await bind('alice@example.com', resource: 'laptop');
      // Enable carbons on laptop.
      final enable = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('enable', {'xmlns': nsCarbons2});
      await aLaptop.iqCaller.request(enable);
      await bind('bob@example.com');

      final laptopMsgs = <Element>[];
      aLaptop.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') laptopMsgs.add(e);
      });

      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
      })..c('body').t('no carbon me');
      m.c('no-copy', {'xmlns': nsHints});
      await aPhone.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      final carbon = laptopMsgs
          .where((e) => e.getChild('sent', nsCarbons2) != null)
          .toList();
      expect(carbon, isEmpty);
    });
  });
}
