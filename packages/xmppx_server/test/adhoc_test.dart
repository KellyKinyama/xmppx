import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0050 Ad-Hoc Commands', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    tearDown(() => server.close());

    test('disco advertises commands feature', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var']);
      expect(feats, contains(nsCommands));
    });

    test('disco#items with commands node lists registered commands', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'uptime',
            name: 'Server uptime',
            execute: (_, __) => null,
          ),
          AdHocCommand(node: 'ping', name: 'Ping', execute: (_, __) => null),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoItems, 'node': nsCommands});
      final reply = await alice.iqCaller.request(iq);
      final q = reply.getChild('query', nsDiscoItems)!;
      expect(q.attrs['node'], nsCommands);
      final items = q.getChildren('item').whereType<Element>().toList();
      final nodes = items.map((e) => e.attrs['node']).toSet();
      expect(nodes, equals({'uptime', 'ping'}));
      for (final it in items) {
        expect(it.attrs['jid'], 'example.com');
      }
    });

    test('execute returns completed result with payload', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'whoami',
            name: 'Echo requester',
            execute: (from, _) =>
                Element('note', {'type': 'info'})..t(from.toString()),
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('command', {
          'xmlns': nsCommands,
          'node': 'whoami',
          'action': 'execute',
        });
      final reply = await alice.iqCaller.request(iq);
      final c = reply.getChild('command', nsCommands)!;
      expect(c.attrs['node'], 'whoami');
      expect(c.attrs['status'], 'completed');
      final note = c.getChild('note')!;
      expect(note.attrs['type'], 'info');
      expect(note.text, startsWith('alice@example.com/'));
    });

    test('unknown command node returns item-not-found', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('command', {
          'xmlns': nsCommands,
          'node': 'nope',
          'action': 'execute',
        });
      await expectLater(alice.iqCaller.request(iq), throwsA(anything));
    });
  });
}
