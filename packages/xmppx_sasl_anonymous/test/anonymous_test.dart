@TestOn('vm')
library;

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_sasl_anonymous/xmppx_sasl_anonymous.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('SASL ANONYMOUS (C31)', () {
    test('server advertises and accepts ANONYMOUS when allowAnonymous=true; '
        'authedJid carries random anon-* local-part', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({}),
        allowAnonymous: true,
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));

      // Force ANONYMOUS selection by stripping the higher-priority
      // mechanisms the Client ctor pre-registers.
      c.saslFactory.unregister('PLAIN');
      c.saslFactory.unregister('SCRAM-SHA-1');
      c.saslFactory.unregister('SCRAM-SHA-256');
      registerAnonymous(c.saslFactory);

      final jid = await c.start(
        jid: parseJid('example.com'),
        password: '',
      );
      expect(jid.domain, 'example.com');
      expect(jid.local, isNotNull);
      expect(jid.local!, startsWith('anon-'));
      expect(jid.local!.length, 'anon-'.length + 16);
      expect(jid.resource, isNotNull);
    });

    test('server with allowAnonymous=false (default) rejects ANONYMOUS '
        'as invalid-mechanism', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));

      c.saslFactory.unregister('PLAIN');
      c.saslFactory.unregister('SCRAM-SHA-1');
      c.saslFactory.unregister('SCRAM-SHA-256');
      registerAnonymous(c.saslFactory);

      await expectLater(
        c.start(jid: parseJid('example.com'), password: ''),
        throwsA(anything),
      );
    });
  });
}
