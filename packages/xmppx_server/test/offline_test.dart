import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

Future<Element> _firstMessage(
  Client c,
  bool Function(Element) test, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final got = Completer<Element>();
  c.events.on('stanza', (Object? e, [Object? _]) {
    if (e is Element && e.name == 'message' && test(e) && !got.isCompleted) {
      got.complete(e);
    }
  });
  return got.future.timeout(timeout);
}

void main() {
  group('xmppx_server offline messages', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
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

    test(
      'messages to offline user are queued and delivered on next login',
      () async {
        // Alice sends to bob while bob has no sessions.
        final alice = await _bind('alice@example.com', 'secret');
        final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'});
        m.c('body').t('hi bob');
        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Bob logs in and sends initial presence; should receive the message.
        final bob = await _bind('bob@example.com', 'hunter2');
        final futureMsg = _firstMessage(bob, (m) {
          return m.getChildText('body') == 'hi bob';
        });
        await bob.send(Element('presence'));
        final got = await futureMsg;
        expect(got.getChildText('body'), 'hi bob');
        // Stored message must carry XEP-0203 <delay/>.
        expect(got.getChild('delay', nsOfflineDelay), isNotNull);
      },
    );

    test('groupchat/headline messages are dropped, not queued', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'headline',
      });
      m.c('body').t('news');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.offlineStore.drain('bob@example.com'), isEmpty);
    });
  });
}
