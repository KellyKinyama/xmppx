import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group(
      'xmppx_server XEP-0133 listings admin commands (C88: '
      'get-registered-users-list, get-active-users-{num,list})', () {
    late Server server;

    Future<Client> bind(String jid, [String password = 's']) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: password)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory(
            {'alice': 's', 'bob': 's', 'carol': 's', 'dave': 's'}),
        admins: {'alice@example.com'},
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element runCmd(String node) {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq.c('command', {
        'xmlns': nsCommands,
        'node': node,
        'action': 'execute',
      });
      return iq;
    }

    List<String> jidValues(Element cmd, String varName) {
      final x = cmd.getChild('x', nsXData)!;
      final field = x
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == varName);
      return field.getChildren('value').map((e) => e.text).toList();
    }

    String numValue(Element cmd, String varName) {
      final x = cmd.getChild('x', nsXData)!;
      final field = x
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == varName);
      return field.getChild('value')!.text;
    }

    test('get-registered-users-list: enumerates all UserStore accounts',
        () async {
      final alice = await bind('alice@example.com');
      final r = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-registered-users-list'));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      final jids = jidValues(cmd, 'registereduserjids').toSet();
      expect(jids, {
        'alice@example.com',
        'bob@example.com',
        'carol@example.com',
        'dave@example.com',
      });
    });

    test('get-active-users-num/list: track bound sessions live', () async {
      final alice = await bind('alice@example.com');

      // Just alice is bound.
      final r1 = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-active-users-num'));
      expect(numValue(r1.getChild('command', nsCommands)!, 'activeuserstotal'),
          '1');
      final r1l = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-active-users-list'));
      expect(
          jidValues(r1l.getChild('command', nsCommands)!, 'activeuserjids')
              .toSet(),
          {'alice@example.com'});

      // Add two more.
      await bind('bob@example.com');
      await bind('carol@example.com');

      final r2 = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-active-users-num'));
      expect(numValue(r2.getChild('command', nsCommands)!, 'activeuserstotal'),
          '3');
      final r2l = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-active-users-list'));
      expect(
          jidValues(r2l.getChild('command', nsCommands)!, 'activeuserjids')
              .toSet(),
          {
            'alice@example.com',
            'bob@example.com',
            'carol@example.com',
          });
    });

    test('non-admin forbidden from listings commands', () async {
      final bob = await bind('bob@example.com');
      for (final node in [
        '$nsAdmin#get-registered-users-list',
        '$nsAdmin#get-active-users-num',
        '$nsAdmin#get-active-users-list',
      ]) {
        await expectLater(
          bob.iqCaller.request(runCmd(node)),
          throwsA(isA<StanzaError>()
              .having((e) => e.condition, 'condition', 'forbidden')),
          reason: node,
        );
      }
    });
  });
}
