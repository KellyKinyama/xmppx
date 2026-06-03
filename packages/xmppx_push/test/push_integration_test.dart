// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// End-to-end XEP-0357 push: Server + PushManager + a stub XmppComponent
// representing the user's app-server. A real Client `bob` logs in and
// sends a chat message to offline `alice`; the server enqueues it
// offline AND the push manager fans out a push-summary notification to
// `push.app.example`, which the stub component captures.

@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_push/xmppx_push.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

class _StubAppServer implements XmppComponent {
  _StubAppServer(this.host);

  @override
  final String host;
  final List<Element> received = [];

  @override
  bool dispatch(
    Element stanza,
    JID from,
    void Function(JID to, Element stanza) deliver,
  ) {
    received.add(stanza);
    return true;
  }

  @override
  Element discoInfoQuery() {
    final q = Element('query', {'xmlns': nsDiscoInfo});
    q.c('identity', {
      'category': 'pubsub',
      'type': 'push',
      'name': 'stub app-server',
    });
    return q;
  }
}

void main() {
  group('xmppx_push C41 integration with xmppx_server', () {
    late _StubAppServer appServer;
    late PushManager push;
    late Server server;

    setUp(() async {
      appServer = _StubAppServer('push.app.example');
      push = PushManager();
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        components: [appServer],
      );
      push.attach(server);
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('enable IQ adds a registration to the store', () async {
      final alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      await alice
          .start(jid: parseJid('alice@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final iq = Element('iq', {'type': 'set'})
        ..c('enable', {
          'xmlns': 'urn:xmpp:push:0',
          'jid': 'push.app.example',
          'node': 'device-A',
        });
      final reply = await alice.iqCaller.request(iq);
      expect(reply.attrs['type'], 'result');

      final regs = push.store.listFor('alice@example.com');
      expect(regs.length, 1);
      expect(regs.single.appServer, 'push.app.example');
      expect(regs.single.node, 'device-A');

      await alice.stop(timeout: const Duration(milliseconds: 500));
    });

    test('disable IQ removes the registration', () async {
      push.store.put(PushRegistration(
        userBare: 'alice@example.com',
        appServer: 'push.app.example',
        node: 'device-A',
      ));

      final alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      await alice
          .start(jid: parseJid('alice@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final iq = Element('iq', {'type': 'set'})
        ..c('disable', {
          'xmlns': 'urn:xmpp:push:0',
          'jid': 'push.app.example',
          'node': 'device-A',
        });
      final reply = await alice.iqCaller.request(iq);
      expect(reply.attrs['type'], 'result');
      expect(push.store.listFor('alice@example.com'), isEmpty);

      await alice.stop(timeout: const Duration(milliseconds: 500));
    });

    test(
        'offline chat message to a registered user fans out a push '
        'notification to the app-server', () async {
      push.store.put(PushRegistration(
        userBare: 'alice@example.com',
        appServer: 'push.app.example',
        node: 'device-A',
      ));

      // Alice never connects → offline.
      final bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      await bob
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final msg = Element('message', {
        'to': 'alice@example.com',
        'type': 'chat',
      });
      msg.c('body').t('hello while offline');
      bob.send(msg);

      // Poll briefly for the push to land at the stub component.
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (appServer.received.isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(appServer.received, isNotEmpty, reason: 'push not received');

      final pushed = appServer.received.first;
      expect(pushed.name, 'message');
      expect(pushed.attrs['from'], 'alice@example.com');
      expect(pushed.attrs['to'], 'push.app.example');

      final pubsub = pushed.getChild('pubsub')!;
      final publish = pubsub.getChild('publish')!;
      expect(publish.attrs['node'], 'device-A');
      final notif = publish.getChild('item')!.getChild('notification')!;
      expect(notif.attrs['xmlns'], 'urn:xmpp:push:0');
      final x = notif.getChild('x', 'jabber:x:data')!;
      final fields = {
        for (final f in x.getChildren('field'))
          f.attrs['var']: f.getChildText('value'),
      };
      expect(fields['FORM_TYPE'], 'urn:xmpp:push:summary');
      expect(fields['message-count'], '1');
      expect(fields['last-message-sender'], startsWith('bob@example.com'));
      expect(fields['last-message-body'], 'hello while offline');

      await bob.stop(timeout: const Duration(milliseconds: 500));
    });

    test('publish-options from enable are echoed in every notification',
        () async {
      final opts = Element('x', {'xmlns': 'jabber:x:data', 'type': 'submit'})
        ..c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t('http://jabber.org/protocol/pubsub#publish-options')
        ..c('field', {'var': 'secret'}).c('value').t('s3cret');
      push.store.put(PushRegistration(
        userBare: 'alice@example.com',
        appServer: 'push.app.example',
        node: 'device-A',
        publishOptions: opts,
      ));

      final bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      await bob
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final msg = Element('message', {
        'to': 'alice@example.com',
        'type': 'chat',
      });
      msg.c('body').t('hi');
      bob.send(msg);

      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (appServer.received.isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(appServer.received, isNotEmpty);
      final pubsub = appServer.received.first.getChild('pubsub')!;
      final po = pubsub.getChild('publish-options');
      expect(po, isNotNull);
      final secret = po!
          .getChild('x', 'jabber:x:data')!
          .getChildren('field')
          .whereType<Element>()
          .firstWhere((f) => f.attrs['var'] == 'secret');
      expect(secret.getChildText('value'), 's3cret');

      await bob.stop(timeout: const Duration(milliseconds: 500));
    });
  });
}
