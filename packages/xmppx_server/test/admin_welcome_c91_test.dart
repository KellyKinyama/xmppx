import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 welcome message (C91)', () {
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
        userStore:
            UserStore.inMemory({'alice': 's', 'bob': 's', 'carol': 's'}),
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

    Future<void> setWelcome(Client admin, String? subject, String body) async {
      final s1 =
          await admin.iqCaller.request(runCmd('$nsAdmin#set-welcome'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      await admin.iqCaller.request(runCmd(
        '$nsAdmin#set-welcome',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          if (subject != null) 'subject': [subject],
          'body': [body],
        }),
      ));
    }

    test('set-welcome then new bind receives headline welcome', () async {
      final alice = await bind('alice@example.com');
      await setWelcome(alice, 'Welcome aboard', 'Glad to have you.');

      final bob = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => bob.stop(timeout: const Duration(milliseconds: 500)));
      final headline = awaitHeadline(bob);
      await bob
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));

      final m = await headline.future.timeout(const Duration(seconds: 3));
      expect(m.attrs['from'], 'example.com');
      expect(m.getChildText('subject'), 'Welcome aboard');
      expect(m.getChildText('body'), 'Glad to have you.');
    });

    test('welcome is delivered only once per bare JID', () async {
      final alice = await bind('alice@example.com');
      await setWelcome(alice, null, 'Hello.');

      // First bind: receives the welcome.
      final bob1 = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => bob1.stop(timeout: const Duration(milliseconds: 500)));
      final got1 = awaitHeadline(bob1);
      await bob1
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));
      await got1.future.timeout(const Duration(seconds: 3));

      // Disconnect, rebind: must NOT receive a second welcome.
      await bob1.stop(timeout: const Duration(milliseconds: 500));

      final bob2 = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => bob2.stop(timeout: const Duration(milliseconds: 500)));
      var got2 = false;
      bob2.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.attrs['type'] == 'headline') {
          got2 = true;
        }
      });
      await bob2
          .start(jid: parseJid('bob@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(got2, isFalse);
    });

    test('delete-welcome: subsequent first-time binds receive nothing',
        () async {
      final alice = await bind('alice@example.com');
      await setWelcome(alice, null, 'Hello.');
      await alice.iqCaller.request(runCmd('$nsAdmin#delete-welcome'));

      // Carol has never bound. Without a welcome configured she gets none.
      final carol = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => carol.stop(timeout: const Duration(milliseconds: 500)));
      var received = false;
      carol.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.attrs['type'] == 'headline') {
          received = true;
        }
      });
      await carol
          .start(jid: parseJid('carol@example.com'), password: 's')
          .timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(received, isFalse);
    });

    test('set-welcome empty body is rejected with note type="error"',
        () async {
      final alice = await bind('alice@example.com');
      final s1 =
          await alice.iqCaller.request(runCmd('$nsAdmin#set-welcome'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final r = await alice.iqCaller.request(runCmd(
        '$nsAdmin#set-welcome',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'body': const <String>[]}),
      ));
      final cmd = r.getChild('command', nsCommands)!;
      expect(cmd.attrs['status'], 'completed');
      final note = cmd.getChild('note');
      expect(note?.attrs['type'], 'error');
    });
  });
}
