import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 MOTD (C85)', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Completer<Element> awaitHeadline(Client c) {
      final completer = Completer<Element>();
      c.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.attrs['type'] == 'headline' &&
            !completer.isCompleted) {
          completer.complete(raw);
        }
      });
      return completer;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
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

    Future<void> setMotd(Client admin, String subject, String body) async {
      final s1 = await admin.iqCaller.request(runCmd('$nsAdmin#set-motd'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      await admin.iqCaller.request(runCmd(
        '$nsAdmin#set-motd',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'subject': [subject],
          'body': [body],
        }),
      ));
    }

    test('set-motd then new bind receives headline MOTD', () async {
      final alice = await bind('alice@example.com');
      await setMotd(alice, 'Welcome', 'Be excellent to each other.');

      // Bob binds AFTER MOTD is set — should receive it on session-bound.
      final bobPort = server.port;
      final bob = await Client.tcp(host: '127.0.0.1', port: bobPort);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final headline = awaitHeadline(bob);
      await bob
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final m = await headline.future.timeout(const Duration(seconds: 3));
      expect(m.attrs['from'], 'example.com');
      expect(m.getChildText('subject'), 'Welcome');
      expect(m.getChildText('body'), 'Be excellent to each other.');
    });

    test('edit-motd: form is pre-filled with current MOTD', () async {
      final alice = await bind('alice@example.com');
      await setMotd(alice, 'Old', 'Old body');

      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#edit-motd'));
      final cmd1 = s1.getChild('command', nsCommands)!;
      final form = cmd1.getChild('x', nsXData)!;
      final subjField =
          form.getChildren('field').firstWhere((f) => f.attrs['var'] == 'subject');
      final bodyField =
          form.getChildren('field').firstWhere((f) => f.attrs['var'] == 'body');
      expect(subjField.getChildText('value'), 'Old');
      expect(bodyField.getChildText('value'), 'Old body');
    });

    test('delete-motd: subsequent binds receive no MOTD', () async {
      final alice = await bind('alice@example.com');
      await setMotd(alice, 'Hi', 'Body');

      // Delete.
      await alice.iqCaller.request(runCmd('$nsAdmin#delete-motd'));

      // Bob now binds and must NOT receive any headline within 1 second.
      final bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      var received = false;
      bob.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.attrs['type'] == 'headline') {
          received = true;
        }
      });
      await bob
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(received, isFalse);
    });
  });
}
