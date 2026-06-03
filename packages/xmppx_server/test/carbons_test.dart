import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0280 message carbons', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<Client> bind(String jid, String pw, {String? resource}) async {
      final c = await Client.tcp(
        host: '127.0.0.1',
        port: server.port,
        resource: resource,
      );
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<void> enableCarbons(Client c) async {
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('enable', {'xmlns': nsCarbons2});
      await c.iqCaller.request(iq).timeout(const Duration(seconds: 3));
    }

    List<Element> collect(Client c, {bool Function(Element)? where}) {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && (where == null || where(e))) out.add(e);
      });
      return out;
    }

    test('received carbon forks message addressed to a full JID', () async {
      final aPhone = await bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      final aLaptop = await bind(
        'alice@example.com',
        'secret',
        resource: 'laptop',
      );
      final bob = await bind('bob@example.com', 'hunter2');
      await enableCarbons(aLaptop);

      final phoneInbox = collect(
        aPhone,
        where: (e) => e.name == 'message' && e.getChildText('body') != null,
      );
      final laptopCarbons = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' && e.getChild('received', nsCarbons2) != null,
      );

      final m = Element('message', {
        'to': 'alice@example.com/phone',
        'type': 'chat',
      })..c('body').t('hello phone');
      await bob.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(phoneInbox.length, 1);
      expect(laptopCarbons.length, 1);
      final fwd = laptopCarbons.first
          .getChild('received', nsCarbons2)!
          .getChild('forwarded', nsForward);
      expect(fwd, isNotNull);
      final inner = fwd!.getChild('message');
      expect(inner?.getChildText('body'), 'hello phone');
      expect(inner?.attrs['from'], contains('bob@example.com'));
    });

    test(
      'sent carbon forks message originated from another resource',
      () async {
        final aPhone = await bind(
          'alice@example.com',
          'secret',
          resource: 'phone',
        );
        final aLaptop = await bind(
          'alice@example.com',
          'secret',
          resource: 'laptop',
        );
        await bind('bob@example.com', 'hunter2');
        await enableCarbons(aLaptop);

        final laptopSentCarbons = collect(
          aLaptop,
          where: (e) =>
              e.name == 'message' && e.getChild('sent', nsCarbons2) != null,
        );

        final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi from phone');
        await aPhone.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        expect(laptopSentCarbons.length, 1);
        final inner = laptopSentCarbons.first
            .getChild('sent', nsCarbons2)!
            .getChild('forwarded', nsForward)!
            .getChild('message');
        expect(inner?.getChildText('body'), 'hi from phone');
      },
    );

    test('<private/> child suppresses carbons', () async {
      final aPhone = await bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      final aLaptop = await bind(
        'alice@example.com',
        'secret',
        resource: 'laptop',
      );
      await bind('bob@example.com', 'hunter2');
      await enableCarbons(aLaptop);

      final laptopCarbons = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' &&
            (e.getChild('sent', nsCarbons2) != null ||
                e.getChild('received', nsCarbons2) != null),
      );

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'});
      m.c('body').t('private');
      m.c('private', {'xmlns': nsCarbons2});
      await aPhone.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(laptopCarbons, isEmpty);
    });

    test('disable turns forking back off', () async {
      final aPhone = await bind(
        'alice@example.com',
        'secret',
        resource: 'phone',
      );
      final aLaptop = await bind(
        'alice@example.com',
        'secret',
        resource: 'laptop',
      );
      final bob = await bind('bob@example.com', 'hunter2');
      await enableCarbons(aLaptop);

      // disable
      final disable = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('disable', {'xmlns': nsCarbons2});
      await aLaptop.iqCaller
          .request(disable)
          .timeout(const Duration(seconds: 3));

      final laptopCarbons = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' && e.getChild('received', nsCarbons2) != null,
      );

      await bob.send(
        Element('message', {'to': 'alice@example.com/phone', 'type': 'chat'})
          ..c('body').t('quiet now'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(laptopCarbons, isEmpty);
      // Keep aPhone alive: it owns the receiving session for the test.
      expect(aPhone, isNotNull);
    });
  });
}
