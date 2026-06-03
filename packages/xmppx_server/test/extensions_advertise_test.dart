import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server advertised passthrough extensions', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    Future<Client> bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<Set<String?>> discoFeatures(Client c) async {
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final reply = await c.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      return reply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
    }

    test('disco#info advertises forward, delay, jingle-msg, '
        'x:conference, oob, attention, spoiler, fallback, reactions, '
        'reply', () async {
      final alice = await bind('alice@example.com', 'secret');
      final feats = await discoFeatures(alice);
      expect(
        feats,
        containsAll(<String>[
          nsForward,
          nsOfflineDelay,
          nsJingleMsg,
          nsXConference,
          nsOob,
          nsAttention,
          nsSpoiler,
          nsFallback,
          nsReactions,
          nsReply,
          nsIdle,
          nsEme,
          nsRosterX,
          nsSecLabel,
          nsHttpAuth,
          nsRtt,
          nsJsonContainer,
        ]),
      );
    });

    Future<List<Element>> exchange(Element payload, {String? type}) async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final inbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') inbox.add(e);
      });

      final m = Element('message', {
        'to': 'bob@example.com',
        if (type != null) 'type': type,
      })..appendChild(payload);
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      return inbox;
    }

    test('XEP-0353 <propose/> passes through to recipient', () async {
      final inbox = await exchange(
        Element('propose', {'xmlns': nsJingleMsg, 'id': 'call-1'})
          ..c('description', {'xmlns': 'urn:xmpp:jingle:apps:rtp:1'}),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final p = inbox.first.getChild('propose', nsJingleMsg);
      expect(p, isNotNull);
      expect(p!.attrs['id'], 'call-1');
    });

    test('XEP-0249 direct MUC invitation <x jabber:x:conference/> passes '
        'through', () async {
      final inbox = await exchange(
        Element('x', {'xmlns': nsXConference, 'jid': 'room@conf.example.com'}),
        type: 'normal',
      );
      expect(inbox.length, 1);
      final x = inbox.first.getChild('x', nsXConference);
      expect(x, isNotNull);
      expect(x!.attrs['jid'], 'room@conf.example.com');
    });

    test(
      'XEP-0066 OOB <x jabber:x:oob/> passes through alongside body',
      () async {
        final alice = await bind('alice@example.com', 'secret');
        final bob = await bind('bob@example.com', 'hunter2');
        final inbox = <Element>[];
        bob.events.on('stanza', (Object? e, [Object? _]) {
          if (e is Element && e.name == 'message') inbox.add(e);
        });

        final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('see attached')
          ..c('x', {'xmlns': nsOob}).c('url').t('https://example.com/file.png');
        await alice.send(m);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        expect(inbox.length, 1);
        final x = inbox.first.getChild('x', nsOob);
        expect(x, isNotNull);
        expect(x!.getChildText('url'), 'https://example.com/file.png');
      },
    );

    test('XEP-0224 <attention/> headline passes through', () async {
      final inbox = await exchange(
        Element('attention', {'xmlns': nsAttention}),
        type: 'headline',
      );
      expect(inbox.length, 1);
      expect(inbox.first.getChild('attention', nsAttention), isNotNull);
    });

    test('XEP-0382 <spoiler/> passes through alongside body', () async {
      final inbox = await exchange(
        Element('spoiler', {'xmlns': nsSpoiler})..t('Plot twist'),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final s = inbox.first.getChild('spoiler', nsSpoiler);
      expect(s, isNotNull);
      expect(s!.text, 'Plot twist');
    });

    test('XEP-0428 <fallback/> passes through', () async {
      final inbox = await exchange(
        Element('fallback', {'xmlns': nsFallback, 'for': nsReply}),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final f = inbox.first.getChild('fallback', nsFallback);
      expect(f, isNotNull);
      expect(f!.attrs['for'], nsReply);
    });

    test('XEP-0444 <reactions/> passes through', () async {
      final inbox = await exchange(
        Element('reactions', {'xmlns': nsReactions, 'id': 'msg-1'})
          ..c('reaction').t('👍')
          ..c('reaction').t('❤️'),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final r = inbox.first.getChild('reactions', nsReactions);
      expect(r, isNotNull);
      expect(r!.attrs['id'], 'msg-1');
      expect(
        r.getChildren('reaction').map((e) => e.text).toList(),
        equals(['👍', '❤️']),
      );
    });

    test('XEP-0461 <reply/> passes through', () async {
      final inbox = await exchange(
        Element('reply', {
          'xmlns': nsReply,
          'to': 'alice@example.com',
          'id': 'msg-1',
        }),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final r = inbox.first.getChild('reply', nsReply);
      expect(r, isNotNull);
      expect(r!.attrs['id'], 'msg-1');
      expect(r.attrs['to'], 'alice@example.com');
    });

    test('XEP-0380 <encryption/> passes through', () async {
      final inbox = await exchange(
        Element('encryption', {
          'xmlns': nsEme,
          'namespace': 'urn:xmpp:omemo:2',
          'name': 'OMEMO',
        }),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final e = inbox.first.getChild('encryption', nsEme);
      expect(e, isNotNull);
      expect(e!.attrs['namespace'], 'urn:xmpp:omemo:2');
      expect(e.attrs['name'], 'OMEMO');
    });

    test('XEP-0144 <x rosterx/> passes through', () async {
      final inbox = await exchange(
        Element('x', {'xmlns': nsRosterX})
          ..c('item', {
            'action': 'add',
            'jid': 'carol@example.com',
            'name': 'Carol',
          }).c('group').t('Friends'),
        type: 'normal',
      );
      expect(inbox.length, 1);
      final x = inbox.first.getChild('x', nsRosterX);
      expect(x, isNotNull);
      final items = x!.getChildren('item').whereType<Element>().toList();
      expect(items, hasLength(1));
      expect(items.first.attrs['jid'], 'carol@example.com');
      expect(items.first.getChildText('group'), 'Friends');
    });

    test('XEP-0258 <securitylabel/> passes through with body', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');
      final inbox = <Element>[];
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message') inbox.add(e);
      });
      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('body').t('classified')
        ..c('securitylabel', {'xmlns': nsSecLabel})
            .c('displaymarking', {'fgcolor': 'black', 'bgcolor': 'red'})
            .t('SECRET');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(inbox.length, 1);
      final sl = inbox.first.getChild('securitylabel', nsSecLabel);
      expect(sl, isNotNull);
      expect(sl!.getChildText('displaymarking'), 'SECRET');
    });

    test('XEP-0070 <confirm http-auth/> passes through', () async {
      final inbox = await exchange(
        Element('confirm', {
          'xmlns': nsHttpAuth,
          'id': 'a7374jnjlalasdf3',
          'method': 'GET',
          'url': 'https://example.com/protected',
        }),
        type: 'normal',
      );
      expect(inbox.length, 1);
      final c = inbox.first.getChild('confirm', nsHttpAuth);
      expect(c, isNotNull);
      expect(c!.attrs['method'], 'GET');
      expect(c.attrs['url'], 'https://example.com/protected');
    });

    test('XEP-0301 <rtt/> passes through', () async {
      final inbox = await exchange(
        Element('rtt', {'xmlns': nsRtt, 'seq': '1', 'event': 'new'})
          ..c('t').t('Hello'),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final r = inbox.first.getChild('rtt', nsRtt);
      expect(r, isNotNull);
      expect(r!.attrs['seq'], '1');
      expect(r.attrs['event'], 'new');
      expect(r.getChildText('t'), 'Hello');
    });

    test('XEP-0335 <json/> container passes through', () async {
      final inbox = await exchange(
        Element('json', {'xmlns': nsJsonContainer})
          ..t('{"sensor":"temp","value":42}'),
        type: 'chat',
      );
      expect(inbox.length, 1);
      final j = inbox.first.getChild('json', nsJsonContainer);
      expect(j, isNotNull);
      expect(j!.text, '{"sensor":"temp","value":42}');
    });

    test('XEP-0319 <idle/> passes through in directed presence', () async {
      final alice = await bind('alice@example.com', 'secret');
      final bob = await bind('bob@example.com', 'hunter2');

      final got = Completer<Element>();
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'presence' &&
            e.attrs['from']?.startsWith('alice@example.com') == true &&
            !got.isCompleted) {
          got.complete(e);
        }
      });

      await alice.send(
        Element('presence', {'to': 'bob@example.com'})
          ..c('idle', {'xmlns': nsIdle, 'since': '2026-06-03T10:00:00Z'}),
      );
      final p = await got.future.timeout(const Duration(seconds: 3));
      final idle = p.getChild('idle', nsIdle);
      expect(idle, isNotNull);
      expect(idle!.attrs['since'], '2026-06-03T10:00:00Z');
    });
  });
}
