import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server last activity (XEP-0012)', () {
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

    Future<Client> _bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    test('server uptime query returns seconds attribute', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final reply = await alice.iqCaller
          .get('example.com', Element('query', {'xmlns': nsLast}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      expect(reply!.name, 'query');
      final seconds = int.tryParse(reply.attrs['seconds'] ?? '');
      expect(seconds, isNotNull);
      expect(seconds! >= 0, isTrue);
    });

    test('query of online user returns seconds=0', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await _bind('bob@example.com', 'hunter2');
      final reply = await alice.iqCaller
          .get('bob@example.com', Element('query', {'xmlns': nsLast}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      expect(reply!.attrs['seconds'], '0');
    });

    test('query of offline user returns seconds since logout', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');
      await bob.stop(timeout: const Duration(milliseconds: 500));
      // Wait at least 1s so the seconds counter ticks above zero.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      final reply = await alice.iqCaller
          .get('bob@example.com', Element('query', {'xmlns': nsLast}))
          .timeout(const Duration(seconds: 3));
      expect(reply, isNotNull);
      final seconds = int.parse(reply!.attrs['seconds']!);
      expect(seconds, greaterThanOrEqualTo(1));
    });
  });
}
