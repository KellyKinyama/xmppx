// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39i: One QUIC client + various server-side scenarios. Proves the
// QUIC transport is a drop-in for c2s by re-running scenarios already
// covered for TCP in xmppx_server/test/server_test.dart.
//
//   * wrong password         -> SASL error
//   * iq ping (XEP-0199)     -> empty result
//   * disco#info on domain   -> server identity
//   * cross-transport route  -> QUIC alice -> TCP bob via one Server

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_quic: one QUIC client + varied server-side scenario', () {
    late Server server;
    late XmppQuicServer quicListener;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore:
            UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      // QUIC listener for alice.
      quicListener = await XmppQuicServer.bind(server, port: 0);
      // TCP listener on the same server for the cross-transport scenario.
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await quicListener.close();
      await server.close();
    });

    Future<Client> connectAlice({String? resource}) async {
      final c = await XmppQuicClient.connect(
        host: '127.0.0.1',
        port: quicListener.port,
        sniHostname: 'localhost',
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 200)));
      return c;
    }

    test('wrong password fails with sasl error over QUIC', () async {
      final client = await connectAlice();
      await expectLater(
        client.start(jid: parseJid('alice@example.com'), password: 'wrong'),
        throwsA(anything),
      );
    });

    test('iq ping (XEP-0199) round-trips over QUIC', () async {
      final client = await connectAlice();
      await client
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 10));

      final ping = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('ping', {'xmlns': 'urn:xmpp:ping'});
      final reply = await client.iqCaller
          .request(ping)
          .timeout(const Duration(seconds: 5));
      expect(reply.attrs['type'], 'result');
      expect(reply.attrs['from'], 'example.com');
    });

    test('disco#info on server domain returns server identity over QUIC',
        () async {
      final client = await connectAlice();
      await client
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 10));

      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': 'http://jabber.org/protocol/disco#info'});
      final reply = await client.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 5));
      final ids = reply
          .getChild('query', 'http://jabber.org/protocol/disco#info')!
          .getChildren('identity')
          .whereType<Element>()
          .toList();
      expect(ids, isNotEmpty);
      expect(ids.first.attrs['category'], 'server');
      expect(ids.first.attrs['type'], 'im');
    });

    test('QUIC client -> TCP client cross-transport message routing',
        () async {
      // Alice on QUIC.
      final alice = await connectAlice(resource: 'phone');
      final aliceJid = await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 10));
      expect(aliceJid.resource, 'phone');

      // Bob on plain TCP, same Server.
      final bob = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: 'laptop',
      );
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 200)));
      final bobJid = await bob
          .start(jid: parseJid('bob@example.com'), password: 'hunter2')
          .timeout(const Duration(seconds: 5));
      expect(bobJid.toString(), 'bob@example.com/laptop');

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && !got.isCompleted) {
          got.complete(e);
        }
      });

      final msg =
          Element('message', {'to': 'bob@example.com', 'type': 'chat'});
      msg.c('body').t('hello from quic alice');
      await alice.send(msg);

      final received = await got.future.timeout(const Duration(seconds: 5));
      expect(received.attrs['from'], 'alice@example.com/phone');
      expect(received.getChildText('body'), 'hello from quic alice');
      expect(server.sessions.length, 2);
    });
  });
}
