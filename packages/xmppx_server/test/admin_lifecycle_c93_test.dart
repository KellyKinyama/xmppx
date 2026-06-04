import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 #shutdown / #restart (C93)', () {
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
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        admins: {'alice@example.com'},
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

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
      fields.forEach((k, vs) {
        final f = x.c('field', {'var': k});
        for (final v in vs) {
          f.c('value').t(v);
        }
      });
      return x;
    }

    Future<String> openSid(Client c, String node) async {
      final r = await c.iqCaller.request(runCmd(node));
      return r.getChild('command', nsCommands)!.attrs['sessionid']!;
    }

    test('#shutdown with delay=0 broadcasts headline and closes server',
        () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');

      final bobHeadline = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.attrs['type'] == 'headline' &&
            e.getChildText('body') == 'Down for upgrade.' &&
            !bobHeadline.isCompleted) {
          bobHeadline.complete(e);
        }
      });

      final shutdownEvt = Completer<void>();
      server.events.on('shutdown', (_, [__]) {
        if (!shutdownEvt.isCompleted) shutdownEvt.complete();
      });

      final sid = await openSid(alice, '$nsAdmin#shutdown');
      await alice.iqCaller.request(runCmd(
        '$nsAdmin#shutdown',
        action: 'complete',
        sessionId: sid,
        form: submitForm({
          'delay': ['0'],
          'announcement': ['Down for upgrade.'],
        }),
      ));

      await bobHeadline.future.timeout(const Duration(seconds: 3));
      await shutdownEvt.future.timeout(const Duration(seconds: 3));
    });

    test('#restart fires "restart" event', () async {
      final alice = await bind('alice@example.com');
      final restartEvt = Completer<void>();
      server.events.on('restart', (_, [__]) {
        if (!restartEvt.isCompleted) restartEvt.complete();
      });

      final sid = await openSid(alice, '$nsAdmin#restart');
      await alice.iqCaller.request(runCmd(
        '$nsAdmin#restart',
        action: 'complete',
        sessionId: sid,
        form: submitForm({'delay': ['0']}),
      ));
      await restartEvt.future.timeout(const Duration(seconds: 3));
    });

    test('#shutdown form contains delay options and announcement field',
        () async {
      final alice = await bind('alice@example.com');
      final r = await alice.iqCaller.request(runCmd('$nsAdmin#shutdown'));
      final form =
          r.getChild('command', nsCommands)!.getChild('x', nsXData)!;
      final fields = form.getChildren('field');
      expect(fields.any((f) => f.attrs['var'] == 'delay'), isTrue);
      expect(fields.any((f) => f.attrs['var'] == 'announcement'), isTrue);
      final delay = fields.firstWhere((f) => f.attrs['var'] == 'delay');
      expect(delay.attrs['type'], 'list-single');
      expect(delay.getChildren('option').length, greaterThanOrEqualTo(5));
    });
  });
}
