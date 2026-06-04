import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 user-management admin commands (C83)', () {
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
      users = UserStore.inMemory({'alice': 's', 'bob': 's'});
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

    test('add-user: first stage returns form; complete creates account',
        () async {
      final alice = await bind('alice@example.com');

      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#add-user'));
      final cmd1 = s1.getChild('command', nsCommands)!;
      expect(cmd1.attrs['status'], 'executing');
      final sid = cmd1.attrs['sessionid']!;
      expect(cmd1.getChild('x', nsXData), isNotNull);

      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#add-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjid': ['carol@example.com'],
          'password': ['p'],
        }),
      ));
      final cmd2 = s2.getChild('command', nsCommands)!;
      expect(cmd2.attrs['status'], 'completed');
      expect(users.exists('carol'), isTrue);

      // New account is usable.
      await bind('carol@example.com', 'p');
    });

    test('add-user: duplicate account reports error note', () async {
      final alice = await bind('alice@example.com');
      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#add-user'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#add-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjid': ['bob@example.com'],
          'password': ['x'],
        }),
      ));
      final cmd2 = s2.getChild('command', nsCommands)!;
      final note = cmd2.getChild('note');
      expect(note?.attrs['type'], 'error');
      expect(note?.text, contains('already exists'));
    });

    test('add-user: cross-domain accountjid rejected', () async {
      final alice = await bind('alice@example.com');
      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#add-user'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#add-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjid': ['eve@other.example'],
          'password': ['p'],
        }),
      ));
      expect(
          s2.getChild('command', nsCommands)!.getChild('note')?.attrs['type'],
          'error');
      expect(users.exists('eve'), isFalse);
    });

    test('end-user-session: disconnects bound sessions', () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');

      final unbound = Completer<void>();
      server.events.on('session-unbound', (j, [_]) {
        if (j is JID && j.bare().toString() == 'bob@example.com' &&
            !unbound.isCompleted) {
          unbound.complete();
        }
      });

      final s1 = await alice.iqCaller
          .request(runCmd('$nsAdmin#end-user-session'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#end-user-session',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjids': ['bob@example.com'],
        }),
      ));
      final cmd2 = s2.getChild('command', nsCommands)!;
      expect(cmd2.attrs['status'], 'completed');
      expect(cmd2.getChild('note')?.text, contains('1 session'));

      await unbound.future.timeout(const Duration(seconds: 3));
    });

    test('delete-user: removes account and disconnects sessions',
        () async {
      final alice = await bind('alice@example.com');
      await bind('bob@example.com');

      final unbound = Completer<void>();
      server.events.on('session-unbound', (j, [_]) {
        if (j is JID && j.bare().toString() == 'bob@example.com' &&
            !unbound.isCompleted) {
          unbound.complete();
        }
      });

      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#delete-user'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#delete-user',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'accountjids': ['bob@example.com'],
        }),
      ));
      expect(s2.getChild('command', nsCommands)!.attrs['status'], 'completed');
      expect(users.exists('bob'), isFalse);
      await unbound.future.timeout(const Duration(seconds: 3));
    });
  });
}
