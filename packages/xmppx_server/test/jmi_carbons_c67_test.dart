import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0353 JMI carbon-eligibility', () {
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

    Element jmiPropose(String to, {Element? extraChild}) {
      final m = Element('message', {'to': to, 'type': 'chat'});
      final propose = m.c('propose', {
        'xmlns': nsJingleMsg,
        'id': 'call-1',
      });
      propose.c('description', {
        'xmlns': 'urn:xmpp:jingle:apps:rtp:1',
        'media': 'audio',
      });
      if (extraChild != null) m.appendChild(extraChild);
      return m;
    }

    test('body-less JMI <propose/> to a full JID generates a sent carbon '
        'for the proposer\'s other resources (no <store/> hint needed)',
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

      final laptopSent = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' && e.getChild('sent', nsCarbons2) != null,
      );

      await aPhone.send(jmiPropose('bob@example.com'));
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(laptopSent, hasLength(1));
      final inner = laptopSent.first
          .getChild('sent', nsCarbons2)!
          .getChild('forwarded', nsForward)!
          .getChild('message');
      expect(inner, isNotNull);
      expect(inner!.getChild('propose', nsJingleMsg), isNotNull);
      expect(inner.getChildText('body'), isNull);
    });

    test('body-less JMI <propose/> to a full JID generates a received '
        'carbon for the callee\'s other resources', () async {
      await bind('alice@example.com', 'secret');
      final bPhone = await bind(
        'bob@example.com',
        'hunter2',
        resource: 'phone',
      );
      final bLaptop = await bind(
        'bob@example.com',
        'hunter2',
        resource: 'laptop',
      );
      await enableCarbons(bLaptop);
      // Just to anchor the deliveredResource: send to bob/phone directly.

      final laptopReceived = collect(
        bLaptop,
        where: (e) =>
            e.name == 'message' &&
            e.getChild('received', nsCarbons2) != null,
      );

      final alice = await bind(
        'alice@example.com',
        'secret',
        resource: 'a2',
      );
      await alice.send(jmiPropose('bob@example.com/phone'));
      // Touch bPhone to suppress unused-local lints.
      expect(bPhone.iqCaller, isNotNull);

      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(laptopReceived, hasLength(1));
      final inner = laptopReceived.first
          .getChild('received', nsCarbons2)!
          .getChild('forwarded', nsForward)!
          .getChild('message');
      expect(inner?.getChild('propose', nsJingleMsg), isNotNull);
    });

    test('JMI message with <private xmlns=carbons:2/> is NOT carboned',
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

      final laptopSent = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' && e.getChild('sent', nsCarbons2) != null,
      );

      final m = jmiPropose(
        'bob@example.com',
        extraChild: Element('private', {'xmlns': nsCarbons2}),
      );
      await aPhone.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(laptopSent, isEmpty);
    });

    test('regression: a body-less message with NO JMI and NO <store/> hint '
        'is still NOT carboned', () async {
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

      final laptopSent = collect(
        aLaptop,
        where: (e) =>
            e.name == 'message' && e.getChild('sent', nsCarbons2) != null,
      );

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('custom', {'xmlns': 'urn:example:foo'});
      await aPhone.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(laptopSent, isEmpty);
    });
  });
}
