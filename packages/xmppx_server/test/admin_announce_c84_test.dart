import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 #announce (C84)', () {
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
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's', 'carol': 's'}),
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

    test('announce: delivers headline to every bound session', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      final carol = await bind('carol@example.com');

      Completer<Element> headlineFor(Client c) {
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

      final bobMsg = headlineFor(bob);
      final carolMsg = headlineFor(carol);
      final aliceMsg = headlineFor(alice);

      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#announce'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#announce',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'subject': ['Maintenance'],
          'body': ['Server will reboot at midnight.'],
        }),
      ));
      final cmd2 = s2.getChild('command', nsCommands)!;
      expect(cmd2.attrs['status'], 'completed');
      expect(cmd2.getChild('note')?.text, contains('3 session'));

      final got = await Future.wait([
        bobMsg.future.timeout(const Duration(seconds: 3)),
        carolMsg.future.timeout(const Duration(seconds: 3)),
        aliceMsg.future.timeout(const Duration(seconds: 3)),
      ]);
      for (final m in got) {
        expect(m.attrs['from'], 'example.com');
        expect(m.getChildText('subject'), 'Maintenance');
        expect(m.getChildText('body'), 'Server will reboot at midnight.');
      }
    });

    test('announce: empty body returns error note', () async {
      final alice = await bind('alice@example.com');
      final s1 = await alice.iqCaller.request(runCmd('$nsAdmin#announce'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      final s2 = await alice.iqCaller.request(runCmd(
        '$nsAdmin#announce',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'body': []}),
      ));
      final cmd2 = s2.getChild('command', nsCommands)!;
      expect(cmd2.getChild('note')?.attrs['type'], 'error');
    });
  });
}
