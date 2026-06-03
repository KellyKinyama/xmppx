@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('XEP-0198 client-side SM auto-handler (C28)', () {
    test('opt-in client sends <enable/>, gets <enabled/>, replies <a/> '
        'to server <r/> so C27 scheduler never times out', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        smAckRequestInterval: const Duration(milliseconds: 80),
        smAckTimeout: const Duration(milliseconds: 250),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));

      // Capture connection errors so we can fail loudly if SM teardown
      // fires anyway.
      Object? capturedError;
      c.connection.events.on('error', (Object? e, [Object? __]) {
        capturedError ??= e;
      });

      await c.start(
        jid: parseJid('alice@example.com'),
        password: 'p',
        enableStreamManagement: true,
      );

      // Wait long enough for several ping cycles (each ~80ms; timeout
      // would fire at ~330ms after enable). 1s is generous.
      await Future<void>.delayed(const Duration(seconds: 1));

      expect(c.smEnabled, isTrue,
          reason: 'server should have echoed <enabled/>');
      expect(capturedError, isNull,
          reason:
              'server should NOT have torn the stream down: $capturedError');
    });

    test('inbound stanza counter advances as messages arrive', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(
          () => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice.start(
        jid: parseJid('alice@example.com'),
        password: 'p',
        enableStreamManagement: true,
      );

      final bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      await bob.start(jid: parseJid('bob@example.com'), password: 'p');

      // Wait for <enabled/> echo.
      final deadline = DateTime.now().add(const Duration(seconds: 1));
      while (DateTime.now().isBefore(deadline) && !alice.smEnabled) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(alice.smEnabled, isTrue);

      final baseline = alice.smInbound;
      for (var i = 0; i < 3; i++) {
        await bob.send(
          Element('message', {'to': 'alice@example.com', 'type': 'chat'})
            ..c('body').t('hi $i'),
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(alice.smInbound, greaterThanOrEqualTo(baseline + 3));
    });
  });
}
