// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// XEP-0055 User Search: legacy form + XEP-0004 x:data form, end-to-end
// against a real Server with the component wired in via `components:`.

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_user_search/xmppx_user_search.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String _nsSearch = 'jabber:iq:search';
const String _nsXData = 'jabber:x:data';

Element _vcard({
  String? nick,
  String? given,
  String? family,
  String? email,
}) {
  final v = Element('vCard', {'xmlns': 'vcard-temp'});
  if (nick != null) v.c('NICKNAME').t(nick);
  if (given != null || family != null) {
    final n = v.c('N');
    if (given != null) n.c('GIVEN').t(given);
    if (family != null) n.c('FAMILY').t(family);
  }
  if (email != null) {
    v.c('EMAIL')
      ..c('INTERNET')
      ..c('USERID').t(email);
  }
  return v;
}

void main() {
  group('XEP-0055 User Search', () {
    const domain = 'example.com';
    const searchHost = 'search.example.com';
    late Server server;
    late Client alice;

    setUp(() async {
      final users = UserStore.inMemory({
        'alice': 'pw',
        'bob': 'pw',
        'carol': 'pw',
        'dave': 'pw',
      });
      final vcards = VCardStore.inMemory();
      vcards.put(
        'alice@$domain',
        _vcard(
          nick: 'al',
          given: 'Alice',
          family: 'Anderson',
          email: 'alice@example.com',
        ),
      );
      vcards.put(
        'bob@$domain',
        _vcard(
          nick: 'bobby',
          given: 'Bob',
          family: 'Brown',
          email: 'bob@example.com',
        ),
      );
      vcards.put(
        'carol@$domain',
        _vcard(
          nick: 'cc',
          given: 'Carol',
          family: 'Brown',
          email: 'carol@elsewhere.org',
        ),
      );
      // dave: no vCard — must still appear with nick=user, jid=full.

      server = Server(
        domain: domain,
        userStore: users,
        vcardStore: vcards,
        components: [
          UserSearchComponent(
            host: searchHost,
            directory: VCardDirectory(
              users: users,
              vcards: vcards,
              domain: domain,
            ),
          ),
        ],
      );
      await server.listen(host: '127.0.0.1', port: 0);

      alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice
          .start(jid: parseJid('alice@$domain'), password: 'pw')
          .timeout(const Duration(seconds: 5));
    });

    tearDown(() async {
      await server.close();
    });

    test('disco#items lists the search component', () async {
      final iq = Element('iq', {'type': 'get', 'to': domain, 'id': 'i1'});
      iq.c('query', {'xmlns': nsDiscoItems});
      final r = await alice.iqCaller.request(iq);
      final items = r.getChild('query', nsDiscoItems)!.getChildren('item');
      expect(items.any((e) => e.attrs['jid'] == searchHost), isTrue);
    });

    test('disco#info advertises jabber:iq:search + directory identity',
        () async {
      final iq = Element('iq', {
        'type': 'get',
        'to': searchHost,
        'id': 'd1',
      });
      iq.c('query', {'xmlns': nsDiscoInfo});
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', nsDiscoInfo)!;
      final ident = q.getChildren('identity').first;
      expect(ident.attrs['category'], 'directory');
      expect(ident.attrs['type'], 'user');
      final features = q
          .getChildren('feature')
          .map((e) => e.attrs['var'])
          .toSet();
      expect(features, containsAll([_nsSearch, _nsXData]));
    });

    test('iq:get returns instructions, legacy fields, and x:data form',
        () async {
      final iq = Element('iq', {'type': 'get', 'to': searchHost, 'id': 'g1'});
      iq.c('query', {'xmlns': _nsSearch});
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', _nsSearch)!;
      expect(q.getChildText('instructions'), isNotNull);
      for (final f in ['first', 'last', 'nick', 'email']) {
        expect(q.getChild(f), isNotNull, reason: 'missing field $f');
      }
      final form = q.getChild('x', _nsXData)!;
      expect(form.attrs['type'], 'form');
      final formType = form
          .getChildren('field')
          .firstWhere((e) => e.attrs['var'] == 'FORM_TYPE');
      expect(formType.getChildText('value'), _nsSearch);
    });

    test('legacy submit by last name finds case-insensitive substring match',
        () async {
      final iq = Element('iq', {'type': 'set', 'to': searchHost, 'id': 's1'});
      iq.c('query', {'xmlns': _nsSearch}).c('last').t('BROWN');
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', _nsSearch)!;
      final items = q.getChildren('item').map((e) => e.attrs['jid']).toSet();
      expect(items, {'bob@$domain', 'carol@$domain'});
    });

    test('legacy submit ANDs multiple fields', () async {
      final iq = Element('iq', {'type': 'set', 'to': searchHost, 'id': 's2'});
      iq
          .c('query', {'xmlns': _nsSearch})
            ..c('last').t('Brown')
            ..c('email').t('elsewhere');
      final r = await alice.iqCaller.request(iq);
      final items = r
          .getChild('query', _nsSearch)!
          .getChildren('item')
          .map((e) => e.attrs['jid'])
          .toList();
      expect(items, ['carol@$domain']);
    });

    test('empty legacy submit returns every entry (incl. vCard-less user)',
        () async {
      final iq = Element('iq', {'type': 'set', 'to': searchHost, 'id': 's3'});
      iq.c('query', {'xmlns': _nsSearch});
      final r = await alice.iqCaller.request(iq);
      final items = r
          .getChild('query', _nsSearch)!
          .getChildren('item')
          .map((e) => e.attrs['jid'])
          .toSet();
      expect(items, {
        'alice@$domain',
        'bob@$domain',
        'carol@$domain',
        'dave@$domain',
      });
      // dave has no vCard, so falls back to nick=user-local-part.
      final dave = r
          .getChild('query', _nsSearch)!
          .getChildren('item')
          .firstWhere((e) => e.attrs['jid'] == 'dave@$domain');
      expect(dave.getChildText('nick'), 'dave');
    });

    test('x:data submit returns reported headers + matching items', () async {
      final iq = Element('iq', {'type': 'set', 'to': searchHost, 'id': 'x1'});
      final q = iq.c('query', {'xmlns': _nsSearch});
      final form = q.c('x', {'xmlns': _nsXData, 'type': 'submit'});
      form
          .c('field', {'var': 'FORM_TYPE'})
          .c('value')
          .t(_nsSearch);
      form
          .c('field', {'var': 'first'})
          .c('value')
          .t('Bob');
      final r = await alice.iqCaller.request(iq);
      final result = r
          .getChild('query', _nsSearch)!
          .getChild('x', _nsXData)!;
      expect(result.attrs['type'], 'result');
      final reportedVars = result
          .getChild('reported')!
          .getChildren('field')
          .map((e) => e.attrs['var'])
          .toList();
      expect(reportedVars, ['jid', 'first', 'last', 'nick', 'email']);
      final items = result.getChildren('item');
      expect(items.length, 1);
      final jidField = items.single
          .getChildren('field')
          .firstWhere((f) => f.attrs['var'] == 'jid');
      expect(jidField.getChildText('value'), 'bob@$domain');
    });

    test('x:data with non-submit type yields modify/bad-request', () async {
      final iq = Element('iq', {'type': 'set', 'to': searchHost, 'id': 'x2'});
      final q = iq.c('query', {'xmlns': _nsSearch});
      q.c('x', {'xmlns': _nsXData, 'type': 'form'});
      Object? thrown;
      try {
        await alice.iqCaller.request(iq);
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isNotNull, reason: 'expected StanzaError');
      expect(thrown.toString(), contains('bad-request'));
    });
  });
}
