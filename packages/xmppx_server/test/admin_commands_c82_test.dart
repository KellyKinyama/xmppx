import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 admin commands (C82)', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore:
            UserStore.inMemory({'alice': 's', 'bob': 's', 'carol': 's'}),
        admins: {'alice@example.com'},
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element discoItems(String node) =>
        Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('query', {'xmlns': nsDiscoItems, 'node': node});

    Element runCmd(String node) =>
        Element('iq', {'type': 'set', 'to': 'example.com'})
          ..c('command',
              {'xmlns': nsCommands, 'node': node, 'action': 'execute'});

    test('admin sees admin commands in disco#items on commands node',
        () async {
      final alice = await bind('alice@example.com');
      final reply = await alice.iqCaller.request(discoItems(nsCommands));
      final nodes = reply
          .getChild('query', nsDiscoItems)!
          .getChildren('item')
          .map((e) => e.attrs['node'])
          .toSet();
      expect(nodes, containsAll([
        '$nsAdmin#get-online-users-num',
        '$nsAdmin#get-online-users-list',
        '$nsAdmin#get-registered-users-num',
      ]));
    });

    test('non-admin sees NO admin commands in disco#items', () async {
      final bob = await bind('bob@example.com');
      final reply = await bob.iqCaller.request(discoItems(nsCommands));
      final nodes = reply
          .getChild('query', nsDiscoItems)!
          .getChildren('item')
          .map((e) => e.attrs['node'])
          .toSet();
      expect(nodes.any((n) => n != null && n.startsWith(nsAdmin)), isFalse);
    });

    test('admin get-online-users-num returns current session count',
        () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');
      final reply = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-online-users-num'));
      final cmd = reply.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      final x = cmd.getChild('x', nsXData)!;
      final field = x
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'onlineuserstotal');
      expect(field.getChildText('value'), '2');
    });

    test('admin get-online-users-list returns bound bare JIDs', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');
      final reply = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-online-users-list'));
      final field = reply
          .getChild('command', nsCommands)!
          .getChild('x', nsXData)!
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'onlineuserjids');
      final jids =
          field.getChildren('value').map((v) => v.text).toSet();
      expect(jids, containsAll(['alice@example.com', 'bob@example.com']));
    });

    test('admin get-registered-users-num returns userStore count',
        () async {
      final alice = await bind('alice@example.com');
      final reply = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-registered-users-num'));
      final field = reply
          .getChild('command', nsCommands)!
          .getChild('x', nsXData)!
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'registereduserstotal');
      expect(field.getChildText('value'), '3');
    });

    test('non-admin invoking admin command gets <forbidden/>', () async {
      final bob = await bind('bob@example.com');
      await expectLater(
        bob.iqCaller.request(runCmd('$nsAdmin#get-online-users-num')),
        throwsA(isA<StanzaError>()
            .having((e) => e.condition, 'condition', 'forbidden')),
      );
    });
  });
}
