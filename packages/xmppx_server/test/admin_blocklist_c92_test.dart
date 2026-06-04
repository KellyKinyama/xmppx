import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0133 #edit-blacklist / #edit-whitelist (C92)', () {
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
        userStore: UserStore.inMemory(
            {'alice': 's', 'bob': 's', 'carol': 's', 'eve': 's'}),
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

    Element submitForm(String field, List<String> values) {
      final x = Element('x', {'xmlns': nsXData, 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      final f = x.c('field', {'var': field});
      for (final v in values) {
        f.c('value').t(v);
      }
      return x;
    }

    Future<void> setList(Client admin,
        {required bool whitelist, required List<String> values}) async {
      final node = whitelist
          ? '$nsAdmin#edit-whitelist'
          : '$nsAdmin#edit-blacklist';
      final field = whitelist ? 'whitelistjids' : 'blacklistjids';
      final s1 = await admin.iqCaller.request(runCmd(node));
      final sid = s1.getChild('command', nsCommands)!.attrs['sessionid']!;
      await admin.iqCaller.request(runCmd(
        node,
        action: 'complete',
        sessionId: sid,
        form: submitForm(field, values),
      ));
    }

    test('blacklisting a bare JID kicks current session and blocks rebind',
        () async {
      final alice = await bind('alice@example.com');
      final eve = await bind('eve@example.com');

      final unbound = Completer<void>();
      server.events.on('session-unbound', (Object? j, [Object? _]) {
        if (j is JID &&
            j.bare().toString() == 'eve@example.com' &&
            !unbound.isCompleted) {
          unbound.complete();
        }
      });

      await setList(alice, whitelist: false, values: ['eve@example.com']);
      await unbound.future.timeout(const Duration(seconds: 3));

      // A fresh bind for eve must also be kicked: the server emits
      // session-bound (we observe and route stanzas using it) but then
      // immediately session-unbound because the bind check kicks it.
      final eveBindUnbound = Completer<void>();
      var sawBound = false;
      server.events.on('session-bound', (Object? j, [Object? _]) {
        if (j is JID && j.bare().toString() == 'eve@example.com') {
          sawBound = true;
        }
      });
      server.events.on('session-unbound', (Object? j, [Object? _]) {
        if (j is JID &&
            j.bare().toString() == 'eve@example.com' &&
            sawBound &&
            !eveBindUnbound.isCompleted) {
          eveBindUnbound.complete();
        }
      });
      final eve2 = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => eve2.stop(timeout: const Duration(milliseconds: 500)));
      // start() may or may not resolve before the kick; we don't care.
      unawaited(eve2
          .start(jid: parseJid('eve@example.com'), password: 's')
          .catchError((_) {}));
      await eveBindUnbound.future.timeout(const Duration(seconds: 3));

      // Sanity: a non-blacklisted user can still bind and stay bound.
      await bind('bob@example.com');
      // Use the kept references to silence unused warnings.
      expect(alice.connection, isNotNull);
      expect(eve.connection, isNotNull);
    });

    test('whitelist mode allows only listed users; everyone else is blocked',
        () async {
      final alice = await bind('alice@example.com');
      // Whitelist alice (so she keeps her admin session) and bob.
      await setList(alice,
          whitelist: true,
          values: ['alice@example.com', 'bob@example.com']);

      await bind('bob@example.com');

      // Carol is not whitelisted: she must be kicked on bind.
      final carolKicked = Completer<void>();
      var sawBound = false;
      server.events.on('session-bound', (Object? j, [Object? _]) {
        if (j is JID && j.bare().toString() == 'carol@example.com') {
          sawBound = true;
        }
      });
      server.events.on('session-unbound', (Object? j, [Object? _]) {
        if (j is JID &&
            j.bare().toString() == 'carol@example.com' &&
            sawBound &&
            !carolKicked.isCompleted) {
          carolKicked.complete();
        }
      });
      final carol = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => carol.stop(timeout: const Duration(milliseconds: 500)));
      unawaited(carol
          .start(jid: parseJid('carol@example.com'), password: 's')
          .catchError((_) {}));
      await carolKicked.future.timeout(const Duration(seconds: 3));
    });

    test(
        'edit-blacklist form is pre-filled with the current entries (sorted)',
        () async {
      final alice = await bind('alice@example.com');
      await setList(alice,
          whitelist: false,
          values: ['zeta.example', 'eve@example.com']);

      final s1 = await alice.iqCaller
          .request(runCmd('$nsAdmin#edit-blacklist'));
      final form = s1.getChild('command', nsCommands)!.getChild('x', nsXData)!;
      final field = form
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'blacklistjids');
      final values =
          field.getChildren('value').map((v) => v.text).toList();
      expect(values, ['eve@example.com', 'zeta.example']);
    });

    test('routeRemoteInbound drops stanzas from a blacklisted remote domain',
        () async {
      final alice = await bind('alice@example.com');
      await setList(alice, whitelist: false, values: ['evil.example']);

      // Bob is online and would normally receive any inbound message
      // routed to him.
      final bob = await bind('bob@example.com');
      var bobGot = false;
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'spam') {
          bobGot = true;
        }
      });

      final msg = Element('message', {
        'type': 'chat',
        'to': 'bob@example.com',
      })..appendChild(Element('body')..t('spam'));
      server.routeRemoteInbound(msg, parseJid('attacker@evil.example'));

      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(bobGot, isFalse);
    });
  });
}
