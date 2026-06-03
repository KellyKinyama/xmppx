import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('Server wired to SqliteStores', () {
    late String dbPath;

    setUp(() {
      dbPath =
          '${Directory.systemTemp.path}/'
          'xmppx_server_${DateTime.now().microsecondsSinceEpoch}.db';
    });
    tearDown(() {
      try {
        File(dbPath).deleteSync();
      } catch (_) {}
    });

    Server openServer(SqliteStores db) {
      return Server(
        domain: 'example.com',
        userStore: db.users,
        rosterStore: db.rosters,
        offlineStore: db.offline,
        vcardStore: db.vcards,
        privateXmlStore: db.privateXml,
        archive: db.archive,
        blockStore: db.blocks,
        inBandRegistration: true,
      );
    }

    test('register + vCard persist across restart', () async {
      var db = SqliteStores.open(dbPath);
      var s = openServer(db);
      await s.listen(host: '127.0.0.1', port: 0);

      // Seed alice directly (in-band registration over the stream is
      // covered by other tests; here we exercise SqliteStores wiring).
      db.users.register('alice', 'secret');

      // Bind alice and set a vCard.
      var alice = await Client.tcp(host: '127.0.0.1', port: s.port);
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));

      final setVc = Element('iq', {'type': 'set'});
      setVc.c('vCard', {'xmlns': nsVCard}).c('FN').t('Alice Persisted');
      await alice.iqCaller.request(setVc).timeout(const Duration(seconds: 3));

      await alice.stop(timeout: const Duration(milliseconds: 500));
      await s.close();
      db.close();

      // Reopen.
      db = SqliteStores.open(dbPath);
      s = openServer(db);
      await s.listen(host: '127.0.0.1', port: 0);
      addTearDown(() async {
        await s.close();
        db.close();
      });

      alice = await Client.tcp(host: '127.0.0.1', port: s.port);
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));

      final getVc = Element('iq', {'type': 'get'})
        ..c('vCard', {'xmlns': nsVCard});
      final reply = await alice.iqCaller
          .request(getVc)
          .timeout(const Duration(seconds: 3));
      final vc = reply.getChild('vCard', nsVCard)!;
      expect(vc.getChildText('FN'), 'Alice Persisted');
    });
  });
}
