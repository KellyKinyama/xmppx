import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart' show StanzaError;
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0050 multi-stage Ad-Hoc Commands', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Element cmd(String node, {String? sessionId, String? action}) {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'});
      iq.c('command', {
        'xmlns': nsCommands,
        'node': node,
        if (sessionId != null) 'sessionid': sessionId,
        if (action != null) 'action': action,
      });
      return iq;
    }

    tearDown(() => server.close());

    test('two-stage wizard: first execute emits sessionid + actions, '
        'second execute completes', () async {
      var stage = 0;
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'wizard',
            name: 'Two-step wizard',
            executeStaged: (from, command, action, sessionId) {
              stage++;
              if (stage == 1) {
                return AdHocResult.executing(
                  payload: Element('step', {'n': '1'}),
                  actions: const ['next', 'complete'],
                  defaultAction: 'next',
                );
              }
              return AdHocResult.completed(
                payload: Element('result')..t('done'),
                noteType: 'info',
                noteText: 'all set',
              );
            },
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final r1 = await alice.iqCaller.request(cmd('wizard'));
      final c1 = r1.getChild('command', nsCommands)!;
      expect(c1.attrs['status'], 'executing');
      final sid = c1.attrs['sessionid'];
      expect(sid, isNotNull);
      expect(sid, isNotEmpty);
      final actions = c1.getChild('actions')!;
      expect(actions.attrs['execute'], 'next');
      final actionNames = actions.children
          .whereType<Element>()
          .map((e) => e.name)
          .toSet();
      expect(actionNames, equals({'next', 'complete'}));
      expect(c1.getChild('step')?.attrs['n'], '1');

      final r2 = await alice.iqCaller.request(
        cmd('wizard', sessionId: sid, action: 'next'),
      );
      final c2 = r2.getChild('command', nsCommands)!;
      expect(c2.attrs['status'], 'completed');
      expect(c2.attrs['sessionid'], sid);
      expect(c2.getChild('actions'), isNull);
      expect(c2.getChild('result')?.text, 'done');
      final note = c2.getChild('note')!;
      expect(note.attrs['type'], 'info');
      expect(note.text, 'all set');
    });

    test('action=cancel ends an executing session without dispatching '
        'to the handler', () async {
      var handlerCalls = 0;
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'wiz2',
            name: 'wiz2',
            executeStaged: (from, command, action, sessionId) {
              handlerCalls++;
              return AdHocResult.executing();
            },
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final r1 = await alice.iqCaller.request(cmd('wiz2'));
      final sid = r1.getChild('command', nsCommands)!.attrs['sessionid']!;
      expect(handlerCalls, 1);

      final r2 = await alice.iqCaller.request(
        cmd('wiz2', sessionId: sid, action: 'cancel'),
      );
      final c2 = r2.getChild('command', nsCommands)!;
      expect(c2.attrs['status'], 'canceled');
      expect(c2.attrs['sessionid'], sid);
      // The handler must NOT have been invoked for the cancel IQ.
      expect(handlerCalls, 1);

      // The session is gone: re-using the sid now is rejected.
      await expectLater(
        alice.iqCaller.request(
          cmd('wiz2', sessionId: sid, action: 'next'),
        ),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('sessionid from a different node is rejected as bad-request',
        () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'a',
            name: 'a',
            executeStaged: (_, __, ___, ____) => AdHocResult.executing(),
          ),
          AdHocCommand(
            node: 'b',
            name: 'b',
            executeStaged: (_, __, ___, ____) => AdHocResult.executing(),
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final rA = await alice.iqCaller.request(cmd('a'));
      final sidA = rA.getChild('command', nsCommands)!.attrs['sessionid']!;

      await expectLater(
        alice.iqCaller.request(cmd('b', sessionId: sidA, action: 'next')),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('sessionid created by user A cannot be driven by user B',
        () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'wiz3',
            name: 'wiz3',
            executeStaged: (_, __, ___, ____) => AdHocResult.executing(),
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');

      final rA = await alice.iqCaller.request(cmd('wiz3'));
      final sid = rA.getChild('command', nsCommands)!.attrs['sessionid']!;

      await expectLater(
        bob.iqCaller.request(cmd('wiz3', sessionId: sid, action: 'next')),
        throwsA(
          isA<StanzaError>().having(
            (e) => e.condition,
            'condition',
            'bad-request',
          ),
        ),
      );
    });

    test('legacy single-step execute still replies completed', () async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's'}),
        adHocCommands: [
          AdHocCommand(
            node: 'echo',
            name: 'echo',
            execute: (from, _) => Element('who')..t(from.toString()),
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);
      final alice = await bind('alice@example.com');

      final r = await alice.iqCaller.request(cmd('echo'));
      final c1 = r.getChild('command', nsCommands)!;
      expect(c1.attrs['status'], 'completed');
      expect(c1.getChild('actions'), isNull);
      expect(c1.getChild('who')?.text, startsWith('alice@example.com'));
    });
  });
}
