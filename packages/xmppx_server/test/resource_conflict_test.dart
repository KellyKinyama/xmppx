@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('resource conflict (RFC 6120 §7.7.2.2)', () {
    test('binding an in-use full JID kicks the older session with '
        '<stream:error><conflict/></stream:error>', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      // First client binds alice/laptop.
      final c1 = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: 'laptop',
      );
      final c1Error = Completer<Object>();
      c1.events.on('error', (Object? e, [Object? __]) {
        if (!c1Error.isCompleted) c1Error.complete(e ?? 'unknown');
      });
      await c1.start(
        jid: JID('alice', 'example.com'),
        password: 'p',
      );
      expect(c1.connection.jid?.toString(), 'alice@example.com/laptop');

      // Second client binds the SAME resource. Server must replace the
      // older session per §7.7.2.2.
      final c2 = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: 'laptop',
      );
      await c2.start(
        jid: JID('alice', 'example.com'),
        password: 'p',
      );
      expect(c2.connection.jid?.toString(), 'alice@example.com/laptop');

      // First client should observe a stream error and disconnect.
      final err = await c1Error.future
          .timeout(const Duration(seconds: 3));
      expect(err.toString().toLowerCase(), contains('conflict'));

      await c1.stop();
      await c2.stop();
    });
  });
}
