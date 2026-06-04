import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group(
      'xmppx_server XEP-0133 user-info admin commands (C87: '
      'change-user-password, get-user-roster, get-user-lastlogin)', () {
    late Server server;
    late UserStore users;

    Future<Client> bind(String jid, [String password = 's']) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: password)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      users = UserStore.inMemory({'alice': 's', 'bob': 's', 'carol': 's'});
      server = Server(
        domain: 'example.com',
        userStore: users,
        admins: {'alice@example.com'},
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Element runCmd(String node,
        {String action = 'execute', String? sessionId, Element? form}) {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      final c = iq.c('command', {
        'xmlns': nsCommands,
        'node': node,
        'action': action,
        if (sessionId != null) 'sessionid': sessionId,
      });
      if (form != null) c.appendChild(form);
      return iq;
    }

    Element submitForm(Map<String, List<String>> fields) {
      final x = Element('x', {'xmlns': nsXData, 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      fields.forEach((key, values) {
        final f = x.c('field', {'var': key});
        for (final v in values) {
          f.c('value').t(v);
        }
      });
      return x;
    }

    Future<String> openSid(Client c, String node) async {
      final s = await c.iqCaller.request(runCmd(node));
      return s.getChild('command', nsCommands)!.attrs['sessionid']!;
    }

    test('change-user-password: updates store and authenticates with new pw',
        () async {
      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#change-user-password');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#change-user-password',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjid': ['bob@example.com'],
          'password': ['NEWp'],
        }),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      expect(cmd.getChild('note')?.attrs['type'], 'info');

      // Old password rejected; new password accepted.
      expect(await users.authenticatePlain(user: 'bob', domain: 'example.com',
          password: 's'), isFalse);
      expect(await users.authenticatePlain(user: 'bob', domain: 'example.com',
          password: 'NEWp'), isTrue);
      await bind('bob@example.com', 'NEWp');
    });

    test('change-user-password: unknown account reports error', () async {
      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#change-user-password');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#change-user-password',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjid': ['ghost@example.com'],
          'password': ['x'],
        }),
      ));
      final note = r.getChild('command', nsCommands)!.getChild('note');
      expect(note?.attrs['type'], 'error');
    });

    test('get-user-roster: returns seeded roster as <query xmlns=iq:roster>',
        () async {
      server.rosterStore.put('bob@example.com', RosterItem(
        jid: parseJid('alice@example.com'),
        name: 'Alice',
        subscription: Subscription.both,
        groups: const ['Friends'],
      ));
      server.rosterStore.put('bob@example.com', RosterItem(
        jid: parseJid('carol@example.com'),
        subscription: Subscription.to,
      ));

      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#get-user-roster');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#get-user-roster',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjid': ['bob@example.com']}),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      final q = cmd.getChild('query', nsRoster);
      expect(q, isNotNull);
      final items = q!.getChildren('item');
      expect(items.length, 2);
      final jids = items.map((e) => e.attrs['jid']).toSet();
      expect(jids, {'alice@example.com', 'carol@example.com'});
      final aliceItem =
          items.firstWhere((e) => e.attrs['jid'] == 'alice@example.com');
      expect(aliceItem.attrs['subscription'], 'both');
      expect(aliceItem.attrs['name'], 'Alice');
      expect(aliceItem.getChild('group')?.text, 'Friends');
    });

    test('get-user-lastlogin: online user reports "online"', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');

      final sid = await openSid(alice, '$nsAdmin#get-user-lastlogin');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#get-user-lastlogin',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjid': ['bob@example.com']}),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      final x = cmd.getChild('x', nsXData);
      expect(x, isNotNull);
      final lastloginField = x!
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == 'lastlogin');
      expect(lastloginField.getChild('value')?.text, 'online');
    });

    test('get-user-lastlogin: never-logged-in user reports "never"',
        () async {
      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#get-user-lastlogin');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#get-user-lastlogin',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjid': ['carol@example.com']}),
      ));
      final x = r
          .getChild('command', nsCommands)!
          .getChild('x', nsXData)!;
      final value = x
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == 'lastlogin')
          .getChild('value')
          ?.text;
      expect(value, 'never');
    });

    test('non-admin forbidden from all three commands', () async {
      final bob = await bind('bob@example.com');
      for (final node in [
        '$nsAdmin#change-user-password',
        '$nsAdmin#get-user-roster',
        '$nsAdmin#get-user-lastlogin',
      ]) {
        await expectLater(
          bob.iqCaller.request(runCmd(node)),
          throwsA(isA<StanzaError>()),
          reason: node,
        );
      }
    });
  });
}
