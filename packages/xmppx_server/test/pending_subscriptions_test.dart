import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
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
  group('PendingSubscriptionsStore (in-memory)', () {
    test('add is idempotent and removal clears', () {
      final s = PendingSubscriptionsStore.inMemory();
      s.add('bob@x', 'alice@x');
      s.add('bob@x', 'alice@x');
      s.add('bob@x', 'carol@x');
      expect(s.pending('bob@x'), ['alice@x', 'carol@x']);
      s.remove('bob@x', 'alice@x');
      expect(s.pending('bob@x'), ['carol@x']);
      s.remove('bob@x', 'carol@x');
      expect(s.pending('bob@x'), isEmpty);
    });
  });

  group('xmppx_server pending subscriptions (RFC 6121 §3.1.3)', () {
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

    test('offline contact receives subscribe on next login', () async {
      final alice = await _bind('alice@example.com', 'secret');
      // Bob is offline. Alice asks to subscribe.
      await alice.send(
        Element('presence', {
          'type': 'subscribe',
          'to': 'bob@example.com',
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      // Bob logs in and sends initial presence (triggers drain).
      final bob = await _bind('bob@example.com', 'hunter2');
      final got = _firstStanza(
        bob,
        (e) =>
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribe' &&
            (e.attrs['from'] ?? '') == 'alice@example.com',
      );
      await bob.send(Element('presence'));
      final pres = await got;
      expect(pres.attrs['to'], 'bob@example.com');
    });

    test('answering subscribed clears the pending record', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await alice.send(
        Element('presence', {
          'type': 'subscribe',
          'to': 'bob@example.com',
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Bob logs in, sends presence, answers subscribed, logs out.
      var bob = await _bind('bob@example.com', 'hunter2');
      final gotSubscribe = _firstStanza(
        bob,
        (e) =>
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribe' &&
            (e.attrs['from'] ?? '') == 'alice@example.com',
      );
      await bob.send(Element('presence'));
      await gotSubscribe;
      await bob.send(
        Element('presence', {
          'type': 'subscribed',
          'to': 'alice@example.com',
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await bob.stop(timeout: const Duration(milliseconds: 500));

      // Re-login. The pending request must NOT replay.
      bob = await _bind('bob@example.com', 'hunter2');
      var replay = false;
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['type'] == 'subscribe' &&
            (e.attrs['from'] ?? '') == 'alice@example.com') {
          replay = true;
        }
      });
      await bob.send(Element('presence'));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(replay, isFalse);
    });
  });
}
