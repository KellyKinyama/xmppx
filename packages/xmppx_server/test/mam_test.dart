import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_error/xmppx_error.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server MAM (XEP-0313 v2 minimal)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    Future<Client> _bind(String jid, String pw) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: pw)
          .timeout(const Duration(seconds: 5));
      return c;
    }

    Future<List<Element>> _collectMam(
      Client c, {
      Duration window = const Duration(milliseconds: 400),
    }) async {
      final out = <Element>[];
      c.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('result', nsMam) != null) {
          out.add(e);
        }
      });
      await Future<void>.delayed(window);
      return out;
    }

    test('query returns archived messages between two users', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final bob = await _bind('bob@example.com', 'hunter2');

      final m = Element('message', {'to': 'bob@example.com', 'type': 'chat'});
      m.c('body').t('hello bob');
      await alice.send(m);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // Run MAM query on alice's archive.
      final collector = _collectMam(alice);
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam, 'queryid': 'q1'});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final messages = await collector;
      final fin = reply.getChild('fin', nsMam);
      expect(fin, isNotNull);
      expect(fin!.attrs['complete'], 'true');
      expect(messages.length, 1);
      final forwarded = messages.first
          .getChild('result', nsMam)!
          .getChild('forwarded', nsForward);
      expect(forwarded, isNotNull);
      final inner = forwarded!.getChild('message');
      expect(inner?.getChildText('body'), 'hello bob');
    });

    test("'with' filter narrows the query to one conversation", () async {
      final alice = await _bind('alice@example.com', 'secret');
      await _bind('bob@example.com', 'hunter2');

      // Two recipients
      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi bob'),
      );
      // Self-message to ensure another archive entry
      await alice.send(
        Element('message', {'to': 'alice@example.com', 'type': 'chat'})
          ..c('body').t('note to self'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final collector = _collectMam(alice);
      final q = Element('query', {'xmlns': nsMam, 'queryid': 'qf'});
      final x = q.c('x', {'xmlns': 'jabber:x:data', 'type': 'submit'});
      x.c('field', {'var': 'with'}).c('value').t('bob@example.com');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..appendChild(q);
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final messages = await collector;
      expect(messages.length, 1);
      final inner = messages.first
          .getChild('result', nsMam)!
          .getChild('forwarded', nsForward)!
          .getChild('message');
      expect(inner?.getChildText('body'), 'hi bob');
    });

    test('wrong FORM_TYPE yields <bad-request/>', () async {
      final alice = await _bind('alice@example.com', 'secret');
      final q = Element('query', {'xmlns': nsMam});
      final x = q.c('x', {'xmlns': 'jabber:x:data', 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t('urn:xmpp:mam:1');
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..appendChild(q);
      StanzaError? err;
      try {
        await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      } on StanzaError catch (e) {
        err = e;
      }
      expect(err, isNotNull);
      expect(err!.condition, 'bad-request');
      expect(err.type, 'modify');
    });

    test("'start' filter excludes earlier messages", () async {
      final alice = await _bind('alice@example.com', 'secret');
      await _bind('bob@example.com', 'hunter2');

      // m1 archived early.
      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('early'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      final cutoff = DateTime.now().toUtc();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('late'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final collector = _collectMam(alice);
      final q = Element('query', {'xmlns': nsMam});
      final x = q.c('x', {'xmlns': 'jabber:x:data', 'type': 'submit'});
      x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t('urn:xmpp:mam:2');
      x.c('field', {'var': 'start'}).c('value').t(cutoff.toIso8601String());
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..appendChild(q);
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final messages = await collector;
      expect(messages.length, 1);
      final body = messages.first
          .getChild('result', nsMam)!
          .getChild('forwarded', nsForward)!
          .getChild('message')!
          .getChildText('body');
      expect(body, 'late');
    });

    test('MAM <result id> equals the stamped XEP-0359 stanza-id', () async {
      final alice = await _bind('alice@example.com', 'secret');
      await _bind('bob@example.com', 'hunter2');
      await alice.send(
        Element('message', {'to': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('with sid'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final collector = _collectMam(alice);
      final iq = Element('iq', {'type': 'set', 'to': 'example.com'})
        ..c('query', {'xmlns': nsMam});
      await alice.iqCaller.request(iq).timeout(const Duration(seconds: 3));
      final messages = await collector;
      expect(messages.length, 1);
      final result = messages.first.getChild('result', nsMam)!;
      final inner = result
          .getChild('forwarded', nsForward)!
          .getChild('message')!;
      final sid = inner.getChild('stanza-id', nsSid);
      expect(sid, isNotNull);
      expect(sid!.attrs['by'], 'example.com');
      final sidValue = sid.attrs['id'];
      expect(sidValue, isNotNull);
      expect(result.attrs['id'], sidValue);
      expect(result.attrs['id'], isNot(startsWith('mam-')));
    });
  });
}
