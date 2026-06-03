@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0198 server-side ack-request scheduler (C27)', () {
    test('server periodically sends <r/> after <enable/>', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        smAckRequestInterval: const Duration(milliseconds: 80),
        smAckTimeout: const Duration(seconds: 5),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final sm = <Element>[];
      c.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element && e.getNS() == nsSm3) sm.add(e);
      });
      await c.start(jid: parseJid('alice@example.com'), password: 'p');
      await c.send(Element('enable', {'xmlns': nsSm3}));

      // Wait for scheduler ticks: expect at least one <r/> within ~500ms.
      final deadline = DateTime.now().add(const Duration(milliseconds: 800));
      while (DateTime.now().isBefore(deadline) &&
          !sm.any((e) => e.name == 'r')) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      expect(sm.where((e) => e.name == 'r').length, greaterThanOrEqualTo(1),
          reason: 'server should have sent at least one periodic <r/>');
    });

    test('server tears down stream with <connection-timeout/> when '
        'client never acks', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        smAckRequestInterval: const Duration(milliseconds: 80),
        smAckTimeout: const Duration(milliseconds: 150),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final saw = Completer<String>();
      void hit(String why) {
        if (!saw.isCompleted) saw.complete(why);
      }
      c.events.on('error', (Object? e, [Object? __]) {
        hit('error:${e?.toString() ?? "unknown"}');
      });
      c.connection.events.on('error', (Object? e, [Object? __]) {
        hit('conn-error:${e?.toString() ?? "unknown"}');
      });
      c.connection.events.on('element', (Object? e, [Object? __]) {
        if (e is Element &&
            (e.name == 'stream:error' || e.localName == 'error') &&
            e.toString().toLowerCase().contains('connection-timeout')) {
          hit('stream-error:${e.toString()}');
        }
      });
      await c.start(jid: parseJid('alice@example.com'), password: 'p');
      await c.send(Element('enable', {'xmlns': nsSm3}));

      // Client never replies to <r/>. Within
      // smAckRequestInterval + smAckTimeout (~230ms) the server should
      // fire connection-timeout. Give it generous slack.
      final why =
          await saw.future.timeout(const Duration(seconds: 3));
      expect(why.toLowerCase(), contains('connection-timeout'));
    });
  });
}
