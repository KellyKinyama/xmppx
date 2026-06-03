import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0215 external service discovery', () {
    late Server server;

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    tearDown(() => server.close());

    Future<Element> requestServices(Client c, {String? type}) async {
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'});
      final s = iq.c('services', {'xmlns': nsExtDisco});
      if (type != null) s.attrs['type'] = type;
      final reply = await c.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      return reply.getChild('services', nsExtDisco)!;
    }

    test('disco#info advertises extdisco:2', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var'])
          .toList();
      expect(feats, contains(nsExtDisco));
    });

    test('no services configured -> empty <services/>', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final svcs = await requestServices(alice);
      expect(svcs.getChildren('service').whereType<Element>(), isEmpty);
    });

    test('configured services are returned with all attrs', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        externalServices: const [
          {
            'host': 'stun.example.com',
            'port': '3478',
            'transport': 'udp',
            'type': 'stun',
          },
          {
            'host': 'turn.example.com',
            'port': '3478',
            'transport': 'udp',
            'type': 'turn',
            'username': 'u1',
            'password': 'p1',
          },
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final svcs = await requestServices(alice);
      final list = svcs.getChildren('service').whereType<Element>().toList();
      expect(list, hasLength(2));
      final stun = list.firstWhere((e) => e.attrs['type'] == 'stun');
      expect(stun.attrs['host'], 'stun.example.com');
      expect(stun.attrs['port'], '3478');
      expect(stun.attrs['transport'], 'udp');
      final turn = list.firstWhere((e) => e.attrs['type'] == 'turn');
      expect(turn.attrs['username'], 'u1');
      expect(turn.attrs['password'], 'p1');
    });

    test('type filter narrows results', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        externalServices: const [
          {'host': 'a', 'type': 'stun', 'port': '1', 'transport': 'udp'},
          {'host': 'b', 'type': 'turn', 'port': '2', 'transport': 'udp'},
          {'host': 'c', 'type': 'turn', 'port': '3', 'transport': 'tcp'},
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final svcs = await requestServices(alice, type: 'turn');
      final hosts = svcs
          .getChildren('service')
          .whereType<Element>()
          .map((e) => e.attrs['host'])
          .toList();
      expect(hosts, unorderedEquals(['b', 'c']));
    });

    test('credentials query returns matched service entries', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        externalServices: const [
          {
            'host': 'turn.example.com',
            'port': '3478',
            'transport': 'udp',
            'type': 'turn',
            'username': 'u1',
            'password': 'p1',
          },
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com', 's');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'});
      iq.c('credentials', {'xmlns': nsExtDisco}).c('service', {
        'host': 'turn.example.com',
        'type': 'turn',
      });
      final reply = await alice.iqCaller.request(iq);
      final creds = reply.getChild('credentials', nsExtDisco)!;
      final list = creds.getChildren('service').whereType<Element>().toList();
      expect(list, hasLength(1));
      expect(list.first.attrs['username'], 'u1');
      expect(list.first.attrs['password'], 'p1');
    });
  });
}
