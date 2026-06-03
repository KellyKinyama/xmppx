@TestOn('vm')
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Returns canned SRV records for one specific (name → target) mapping.
class _StubResolver implements SrvResolver {
  _StubResolver(this.records);
  final Map<String, List<SrvRecord>> records;

  @override
  Future<List<SrvRecord>> lookup(String name) async =>
      records[name] ?? const [];
}

void main() {
  group('S2SManager DNS SRV auto-resolution (C18)', () {
    test('outbound to an un-registered peer is auto-resolved via SRV',
        () async {
      final srvA = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      final srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvA.listen(host: '127.0.0.1', port: 0);
      await srvB.listen(host: '127.0.0.1', port: 0);

      final s2sB = S2SManager(server: srvB, secret: 'secret-b');
      final bS2sPort = await s2sB.listen(host: '127.0.0.1', port: 0);

      // A has NO pre-registered peer for b.example — it must auto-resolve.
      final resolver = _StubResolver({
        '_xmpp-server._tcp.b.example': [
          SrvRecord(
            priority: 10,
            weight: 0,
            port: bS2sPort,
            target: '127.0.0.1',
          ),
        ],
      });
      final s2sA = S2SManager(
        server: srvA,
        secret: 'secret-a',
        srvResolver: resolver,
      );
      final aS2sPort = await s2sA.listen(host: '127.0.0.1', port: 0);

      // B still has to know about A for the dialback verify-back path.
      s2sB.registerPeer(S2SPeer('a.example', '127.0.0.1', aS2sPort));

      addTearDown(() async {
        await s2sA.close();
        await s2sB.close();
        await srvA.close();
        await srvB.close();
      });

      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      addTearDown(
        () => bob.stop(timeout: const Duration(milliseconds: 500)),
      );
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == 'hello via SRV' &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      addTearDown(
        () => alice.stop(timeout: const Duration(milliseconds: 500)),
      );
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(
        Element('message', {
          'to': 'bob@b.example',
          'type': 'chat',
          'id': 'srv-1',
        })..appendChild(Element('body')..t('hello via SRV')),
      );

      final received = await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw StateError('bob never got the message'),
      );
      expect(received.attrs['from'], startsWith('alice@a.example'));
      expect(received.getChild('body')?.text, 'hello via SRV');
    });
  });
}
