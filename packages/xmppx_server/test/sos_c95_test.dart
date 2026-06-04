import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0455 service outage status (C95)', () {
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

    Element submitForm(String formType, Map<String, List<String>> fields) {
      final x = Element('x', {'xmlns': nsXData, 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(formType);
      fields.forEach((k, vs) {
        final f = x.c('field', {'var': k});
        for (final v in vs) {
          f.c('value').t(v);
        }
      });
      return x;
    }

    Future<Element> discoInfo(Client c) async {
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'});
      iq.c('query', {'xmlns': nsDiscoInfo});
      return c.iqCaller.request(iq);
    }

    Element? findSosForm(Element discoResult) {
      final q = discoResult.getChild('query', nsDiscoInfo);
      if (q == null) return null;
      for (final x in q.getChildren('x')) {
        if (x.getNS() != nsXData) continue;
        final ft = x.getChildren('field').firstWhere(
              (f) => f.attrs['var'] == 'FORM_TYPE',
              orElse: () => Element('field'),
            );
        if (ft.getChildText('value') == nsSos) return x;
      }
      return null;
    }

    test('no SOS configured: disco#info has no SOS form', () async {
      final alice = await bind('alice@example.com');
      final r = await discoInfo(alice);
      expect(findSosForm(r), isNull);
    });

    test('after #sos#set, disco#info contains the SOS form with submitted '
        'fields', () async {
      final alice = await bind('alice@example.com');
      final s1 = await alice.iqCaller.request(runCmd('$nsSos#set'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      await alice.iqCaller.request(runCmd(
        '$nsSos#set',
        action: 'complete',
        sessionId: sid,
        form: submitForm(nsSos, {
          'severity': ['major'],
          'expected_end': ['2026-06-04T18:00Z'],
          'message': ['Database upgrade in progress.'],
        }),
      ));

      // Any client (need not be admin) can read disco#info.
      final bob = await bind('bob@example.com');
      final r = await discoInfo(bob);
      final x = findSosForm(r);
      expect(x, isNotNull);
      final fields = x!
          .getChildren('field')
          .where((f) => f.attrs['var'] != 'FORM_TYPE')
          .toList();
      final byVar = {
        for (final f in fields) f.attrs['var']: f.getChildText('value')
      };
      expect(byVar['severity'], 'major');
      expect(byVar['expected_end'], '2026-06-04T18:00Z');
      expect(byVar['message'], 'Database upgrade in progress.');
    });

    test('#sos#clear removes the SOS form from disco#info', () async {
      final alice = await bind('alice@example.com');
      final s1 = await alice.iqCaller.request(runCmd('$nsSos#set'));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      await alice.iqCaller.request(runCmd(
        '$nsSos#set',
        action: 'complete',
        sessionId: sid,
        form: submitForm(nsSos, {'severity': ['minor']}),
      ));
      expect(findSosForm(await discoInfo(alice)), isNotNull);
      await alice.iqCaller.request(runCmd('$nsSos#clear'));
      expect(findSosForm(await discoInfo(alice)), isNull);
    });

    test('non-admin cannot run #sos#set', () async {
      final bob = await bind('bob@example.com');
      var failed = false;
      try {
        await bob.iqCaller
            .request(runCmd('$nsSos#set'))
            .timeout(const Duration(seconds: 3));
      } catch (_) {
        failed = true;
      }
      expect(failed, isTrue);
    });
  });
}
