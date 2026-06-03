import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('SqliteStores (in-memory)', () {
    late SqliteStores db;

    setUp(() {
      db = SqliteStores.openInMemory();
    });
    tearDown(() => db.close());

    test('users: register / lookup / authenticate / exists', () {
      expect(db.users.exists('alice'), isFalse);
      expect(db.users.register('alice', 'secret'), isTrue);
      expect(db.users.register('alice', 'other'), isFalse);
      expect(db.users.exists('alice'), isTrue);
      expect(db.users.lookupPassword('alice'), 'secret');
      expect(
        db.users.authenticatePlain(
          user: 'alice',
          password: 'secret',
          domain: 'example.com',
        ),
        isTrue,
      );
      expect(
        db.users.authenticatePlain(
          user: 'alice',
          password: 'wrong',
          domain: 'example.com',
        ),
        isFalse,
      );
    });

    test('roster: put bumps version, get round-trips groups', () {
      expect(db.rosters.version('alice@x'), '0');
      db.rosters.put(
        'alice@x',
        RosterItem(
          jid: parseJid('bob@x'),
          name: 'Bob',
          subscription: Subscription.both,
          groups: ['Friends', 'Work'],
        ),
      );
      expect(db.rosters.version('alice@x'), '1');
      final items = db.rosters.get('alice@x');
      expect(items, hasLength(1));
      expect(items.first.name, 'Bob');
      expect(items.first.subscription, Subscription.both);
      expect(items.first.groups, ['Friends', 'Work']);

      // upsert same contact updates rather than duplicating
      db.rosters.put(
        'alice@x',
        RosterItem(
          jid: parseJid('bob@x'),
          name: 'Bobby',
          subscription: Subscription.to,
        ),
      );
      expect(db.rosters.get('alice@x'), hasLength(1));
      expect(db.rosters.getItem('alice@x', 'bob@x')!.name, 'Bobby');
      expect(db.rosters.version('alice@x'), '2');

      expect(db.rosters.remove('alice@x', 'bob@x'), isTrue);
      expect(db.rosters.version('alice@x'), '3');
      expect(db.rosters.remove('alice@x', 'bob@x'), isFalse);
      expect(db.rosters.version('alice@x'), '3');
    });

    test('offline: enqueue stamps delay, drain clears', () {
      final msg = Element('message', {'from': 'a@x', 'to': 'b@x'})
        ..c('body').t('hi');
      db.offline.enqueue('b@x', msg);
      db.offline.enqueue('b@x', Element('message')..c('body').t('hi2'));
      final drained = db.offline.drain('b@x');
      expect(drained, hasLength(2));
      expect(drained.first.getChild('delay', 'urn:xmpp:delay'), isNotNull);
      expect(db.offline.drain('b@x'), isEmpty);
    });

    test('vcards: upsert round-trips full element', () {
      final vc = Element('vCard', {'xmlns': 'vcard-temp'})
        ..c('FN').t('Alice Example');
      db.vcards.put('alice@x', vc);
      final got = db.vcards.get('alice@x')!;
      expect(got.name, 'vCard');
      expect(got.attrs['xmlns'], 'vcard-temp');
      expect(got.getChildText('FN'), 'Alice Example');

      db.vcards.put(
        'alice@x',
        Element('vCard', {'xmlns': 'vcard-temp'})..c('FN').t('Updated'),
      );
      expect(db.vcards.get('alice@x')!.getChildText('FN'), 'Updated');
    });

    test('mam: archives copy for sender + recipient, with-filter narrows', () {
      Element m(String body) =>
          Element('message', {'type': 'chat'})..c('body').t(body);
      db.archive.archive(fromBare: 'a@x', toBare: 'b@x', stanza: m('hi'));
      db.archive.archive(fromBare: 'a@x', toBare: 'c@x', stanza: m('yo'));
      db.archive.archive(fromBare: 'a@x', toBare: 'a@x', stanza: m('self'));

      expect(db.archive.query(ownerBare: 'a@x'), hasLength(3));
      expect(db.archive.query(ownerBare: 'a@x', withBare: 'b@x'), hasLength(1));
      expect(db.archive.query(ownerBare: 'b@x'), hasLength(1));
      expect(db.archive.query(ownerBare: 'c@x'), hasLength(1));
      // ids carry numeric sqlite rowid
      expect(
        db.archive.query(ownerBare: 'a@x').first.id,
        matches(RegExp(r'^mam-\d+$')),
      );
    });

    test('blocks: block/unblock semantics + isBlocked', () {
      final added = db.blocks.block('alice@x', ['eve@x', 'mal@x']);
      expect(added, {'eve@x', 'mal@x'});
      expect(db.blocks.block('alice@x', ['eve@x']), isEmpty);
      expect(db.blocks.list('alice@x'), {'eve@x', 'mal@x'});
      expect(db.blocks.isBlocked('alice@x', 'eve@x'), isTrue);
      expect(db.blocks.isBlocked('alice@x', 'bob@x'), isFalse);
      expect(db.blocks.unblock('alice@x', ['eve@x']), {'eve@x'});
      // unblock with empty list clears
      expect(db.blocks.unblock('alice@x', const []), {'mal@x'});
      expect(db.blocks.list('alice@x'), isEmpty);
    });

    test('privateXml: keyed by (name, xmlns)', () {
      final bm = Element('storage', {'xmlns': 'storage:bookmarks'})
        ..c('conference', {'jid': 'r@conf'}).c('nick').t('Al');
      db.privateXml.put('alice@x', bm);
      final got = db.privateXml.get('alice@x', 'storage', 'storage:bookmarks')!;
      expect(got.getChild('conference')!.attrs['jid'], 'r@conf');
      expect(db.privateXml.get('alice@x', 'storage', 'other:ns'), isNull);
    });

    test('survives reopen on a file-backed db', () {
      final tmp =
          '${Directory.systemTemp.path}/'
          'xmppx_sqlite_${DateTime.now().microsecondsSinceEpoch}.db';
      var s = SqliteStores.open(tmp);
      addTearDown(() {
        try {
          File(tmp).deleteSync();
        } catch (_) {}
      });
      s.users.register('alice', 'secret');
      s.rosters.put(
        'alice@x',
        RosterItem(jid: parseJid('bob@x'), subscription: Subscription.both),
      );
      s.close();

      s = SqliteStores.open(tmp);
      expect(s.users.lookupPassword('alice'), 'secret');
      expect(s.rosters.get('alice@x'), hasLength(1));
      expect(s.rosters.version('alice@x'), '1');
      s.close();
    });
  });
}
