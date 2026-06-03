import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0079 AMP', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Element ampWith({
      required String value,
      required String action,
      String? body,
    }) {
      final m = Element('message', {
        'to': 'bob@example.com',
        'type': 'chat',
        'id': 'amp-1',
      });
      if (body != null) m.c('body').t(body);
      m.c('amp', {'xmlns': nsAmp}).c('rule', {
        'condition': 'deliver',
        'value': value,
        'action': action,
      });
      return m;
    }

    test('disco advertises AMP', () async {
      final alice = await bind('alice@example.com');
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await alice.iqCaller.request(iq);
      final feats = reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var']);
      expect(feats, contains(nsAmp));
    });

    test(
      'deliver=stored action=error bounces when recipient offline',
      () async {
        final alice = await bind('alice@example.com');
        final errors = <Element>[];
        alice.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element &&
              e.name == 'message' &&
              e.attrs['type'] == 'error') {
            errors.add(e);
          }
        });
        await alice.send(ampWith(value: 'stored', action: 'error', body: 'hi'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(errors, hasLength(1));
        final amp = errors.first.getChild('amp', nsAmp)!;
        expect(amp.attrs['status'], 'error');
        final rule = amp.getChild('rule')!;
        expect(rule.attrs['value'], 'stored');
        expect(rule.attrs['action'], 'error');
      },
    );

    test(
      'deliver=stored action=drop silently consumes (no offline store)',
      () async {
        final alice = await bind('alice@example.com');
        final got = <Element>[];
        alice.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element) got.add(e);
        });
        await alice.send(
          ampWith(value: 'stored', action: 'drop', body: 'gone'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        // No bounce came back.
        expect(got.where((e) => e.attrs['type'] == 'error'), isEmpty);
        // Now bring bob online: he must NOT receive the dropped message.
        final bob = await bind('bob@example.com');
        final bobInbox = <Element>[];
        bob.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element && e.name == 'message') bobInbox.add(e);
        });
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(bobInbox, isEmpty);
      },
    );

    test('deliver=direct action=notify delivers and notifies sender', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      final bobInbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && e.attrs['type'] != 'error') {
          bobInbox.add(e);
        }
      });
      final aliceNotes = <Element>[];
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') {
          final amp = e.getChild('amp', nsAmp);
          if (amp != null && amp.attrs['status'] == 'notify') {
            aliceNotes.add(e);
          }
        }
      });
      await alice.send(
        ampWith(value: 'direct', action: 'notify', body: 'ping'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(bobInbox, hasLength(1));
      expect(bobInbox.first.getChildText('body'), 'ping');
      expect(aliceNotes, hasLength(1));
      final amp = aliceNotes.first.getChild('amp', nsAmp)!;
      expect(amp.attrs['to'], 'bob@example.com');
      expect(amp.getChild('rule')!.attrs['action'], 'notify');
    });

    test('no matching rule -> plain delivery, no notification', () async {
      final alice = await bind('alice@example.com');
      final bob = await bind('bob@example.com');
      final aliceNotes = <Element>[];
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('amp', nsAmp)?.attrs['status'] != null) {
          aliceNotes.add(e);
        }
      });
      final bobInbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && e.attrs['type'] != 'error') {
          bobInbox.add(e);
        }
      });
      // Rule says "if stored, notify" — but bob is online, so delivery
      // is direct and rule doesn't match.
      await alice.send(ampWith(value: 'stored', action: 'notify', body: 'hey'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(bobInbox, hasLength(1));
      expect(aliceNotes, isEmpty);
    });
  });
}
