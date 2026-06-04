import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group(
      'xmppx_server XEP-0133 disable/reenable admin commands (C89)', () {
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

    test('disable-user: kicks sessions, blocks subsequent auth', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');

      final unbound = Completer<void>();
      server.events.on('session-unbound', (j, [_]) {
        if (j is JID && j.bare().toString() == 'bob@example.com' &&
            !unbound.isCompleted) {
          unbound.complete();
        }
      });

      final sid = await openSid(alice, '$nsAdmin#disable-user');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#disable-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjids': ['bob@example.com']}),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      expect(cmd.getChild('note')?.attrs['type'], 'info');
      expect(users.isDisabled('bob'), isTrue);
      await unbound.future.timeout(const Duration(seconds: 3));

      // Reconnect attempt with correct password is rejected.
      await expectLater(
        Client.tcp(host: '127.0.0.1', port: server.port).then((c) {
          addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
          return c
              .start(jid: parseJid('bob@example.com'), password: 's')
              .timeout(const Duration(seconds: 3));
        }),
        throwsA(anything),
      );
    });

    test('reenable-user: clears flag and restores login', () async {
      users.disableUser('bob');
      expect(users.isDisabled('bob'), isTrue);

      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#reenable-user');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#reenable-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjids': ['bob@example.com']}),
      ));
      expect(r.getChild('command', nsCommands)!.attrs['status'], 'completed');
      expect(users.isDisabled('bob'), isFalse);

      // Now bob can log in.
      await bind('bob@example.com');
    });

    test('reenable-user: re-enabling an already-enabled user is reported as skipped',
        () async {
      final alice = await bind('alice@example.com');
      final sid = await openSid(alice, '$nsAdmin#reenable-user');
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#reenable-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'accountjids': ['bob@example.com']}),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      expect(cmd.getChild('note')?.text, contains('skipped 1'));
    });

    test('get-disabled-users-num/list: reflect store contents', () async {
      users.disableUser('bob');
      users.disableUser('carol');

      final alice = await bind('alice@example.com');
      final n = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-disabled-users-num'));
      final nCmd = n.getChild('command', nsCommands)!;
      final nField = nCmd
          .getChild('x', nsXData)!
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == 'disableduserstotal');
      expect(nField.getChild('value')?.text, '2');

      final l = await alice.iqCaller
          .request(runCmd('$nsAdmin#get-disabled-users-list'));
      final lField = l
          .getChild('command', nsCommands)!
          .getChild('x', nsXData)!
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == 'disableduserjids');
      expect(
          lField.getChildren('value').map((e) => e.text).toSet(),
          {'bob@example.com', 'carol@example.com'});
    });

    test('non-admin forbidden from all C89 commands', () async {
      final bob = await bind('bob@example.com');
      for (final node in [
        '$nsAdmin#disable-user',
        '$nsAdmin#reenable-user',
        '$nsAdmin#get-disabled-users-num',
        '$nsAdmin#get-disabled-users-list',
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
