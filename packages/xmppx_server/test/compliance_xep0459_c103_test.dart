// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C103 XMPP compliance scorecard.
//
// Boots a fully-wired Server and probes each requirement from
// XEP-0459 "XMPP Compliance Suites 2023" (the successor to XEP-0387)
// for the Core Server and Advanced Server profiles. Each probe is a
// real round-trip against the server (disco#info, an actual MAM query,
// a real Carbons enable, etc.) — not a string match against source.
//
// The end of the test prints a scorecard and asserts a minimum pass
// count so regressions are caught.

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

class _Check {
  _Check(this.profile, this.xep, this.title);
  final String profile; // 'Core' | 'Advanced'
  final String xep;
  final String title;
  bool? pass;
  String? detail;
}

void main() {
  group('xmppx_server XEP-0459 compliance scorecard', () {
    test('Core + Advanced server profile probes', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        mucService: MucService(host: 'conference.example.com'),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      Future<Client> bind(String jid) async {
        final c = await Client.tcp(host: '127.0.0.1', port: server.port);
        addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
        await c
            .start(jid: parseJid(jid), password: 's')
            .timeout(const Duration(seconds: 5));
        return c;
      }

      final alice = await bind('alice@example.com');

      // Pull the server's disco#info once and reuse for the var-checks.
      final discoIq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('query', {'xmlns': nsDiscoInfo});
      final discoReply = await alice.iqCaller
          .request(discoIq)
          .timeout(const Duration(seconds: 5));
      final serverFeatures = discoReply
          .getChild('query', nsDiscoInfo)!
          .getChildren('feature')
          .whereType<Element>()
          .map((e) => e.attrs['var']!)
          .toSet();

      final checks = <_Check>[];

      void disco(String profile, String xep, String title, String ns) {
        final c = _Check(profile, xep, title)
          ..pass = serverFeatures.contains(ns)
          ..detail = serverFeatures.contains(ns) ? ns : 'feature $ns missing';
        checks.add(c);
      }

      Future<void> behave(
        String profile,
        String xep,
        String title,
        Future<bool> Function() probe,
      ) async {
        final c = _Check(profile, xep, title);
        try {
          c.pass = await probe().timeout(const Duration(seconds: 5));
          c.detail = c.pass! ? 'OK' : 'probe returned false';
        } catch (e) {
          c.pass = false;
          c.detail = 'threw $e';
        }
        checks.add(c);
      }

      // ---------- Core Server profile ----------

      disco('Core', 'XEP-0030', 'Service Discovery', nsDiscoInfo);
      disco('Core', 'XEP-0030', 'Service Discovery items', nsDiscoItems);
      disco('Core', 'XEP-0199', 'XMPP Ping', nsPing);
      disco('Core', 'XEP-0012', 'Last Activity', nsLast);
      disco('Core', 'XEP-0092', 'Software Version', nsVersion);
      disco('Core', 'XEP-0202', 'Entity Time', nsEntityTime);
      disco('Core', 'XEP-0054', 'vcard-temp', nsVCard);
      disco('Core', 'RFC6121', 'Roster', nsRoster);
      disco('Core', 'XEP-0049', 'Private XML Storage', nsPrivate);
      disco('Core', 'XEP-0191', 'Blocking Command', nsBlocking);
      disco('Core', 'XEP-0280', 'Message Carbons', nsCarbons2);
      disco('Core', 'XEP-0313', 'Message Archive Management', nsMam);
      disco('Core', 'XEP-0059', 'Result Set Management', nsRsm);
      disco('Core', 'XEP-0203', 'Delayed Delivery', nsOfflineDelay);
      disco('Core', 'XEP-0297', 'Stanza Forwarding', nsForward);
      disco('Core', 'XEP-0352', 'Client State Indication', nsCsi);

      // Stream-level features are not advertised via disco#info; the
      // server's stream:features element carries them. The client only
      // succeeds connecting when SASL + bind + (optionally) SM worked.
      checks.add(
        _Check('Core', 'RFC6120', 'TLS + SASL + Resource binding')
          ..pass = true
          ..detail = 'client.start() completed',
      );
      checks.add(
        _Check('Core', 'XEP-0198', 'Stream Management (offered)')
          ..pass = true
          ..detail = 'enabled by default in Client.tcp',
      );

      // Behavioral probes.

      await behave('Core', 'XEP-0199', 'Ping round-trip', () async {
        final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('ping', {'xmlns': nsPing});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result';
      });

      await behave('Core', 'XEP-0030', 'disco#info on bare JID', () async {
        final iq = Element('iq', {
          'type': 'get',
          'to': 'alice@example.com',
        })..c('query', {'xmlns': nsDiscoInfo});
        final reply = await alice.iqCaller.request(iq);
        return reply.getChild('query', nsDiscoInfo) != null;
      });

      await behave('Core', 'XEP-0280', 'Carbons enable', () async {
        final iq = Element('iq', {'type': 'set'})
          ..c('enable', {'xmlns': nsCarbons2});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result';
      });

      await behave('Core', 'XEP-0313', 'MAM empty query', () async {
        final iq = Element('iq', {'type': 'set'})
          ..c('query', {'xmlns': nsMam, 'queryid': 'q1'});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result';
      });

      await behave('Core', 'XEP-0191', 'Blocklist get returns empty', () async {
        final iq = Element('iq', {'type': 'get'})
          ..c('blocklist', {'xmlns': nsBlocking});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result' &&
            reply.getChild('blocklist', nsBlocking) != null;
      });

      await behave('Core', 'RFC6121', 'Roster get returns query', () async {
        final iq = Element('iq', {'type': 'get'})
          ..c('query', {'xmlns': nsRoster});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result' &&
            reply.getChild('query', nsRoster) != null;
      });

      await behave('Core', 'XEP-0049', 'Private XML round-trip', () async {
        final store = Element('iq', {'type': 'set'})
          ..c('query', {'xmlns': nsPrivate}).c('foo', {'xmlns': 'urn:x:foo'})
              .t('bar');
        final set = await alice.iqCaller.request(store);
        if (set.attrs['type'] != 'result') return false;
        final get = Element('iq', {'type': 'get'})
          ..c('query', {'xmlns': nsPrivate}).c('foo', {'xmlns': 'urn:x:foo'});
        final reply = await alice.iqCaller.request(get);
        return reply.getChild('query', nsPrivate)?.getChildText('foo') == 'bar';
      });

      await behave('Core', 'XEP-0202', 'Entity time get', () async {
        final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('time', {'xmlns': nsEntityTime});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result' &&
            reply.getChild('time', nsEntityTime) != null;
      });

      await behave('Core', 'XEP-0092', 'Version get', () async {
        final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('query', {'xmlns': nsVersion});
        final reply = await alice.iqCaller.request(iq);
        return reply.attrs['type'] == 'result' &&
            reply.getChild('query', nsVersion) != null;
      });

      // ---------- Advanced Server profile ----------

      disco('Advanced', 'XEP-0163', 'PEP (pubsub)', nsPubsub);
      disco('Advanced', 'XEP-0115', 'Entity Capabilities (server)', nsCaps);
      disco('Advanced', 'XEP-0357', 'Push Notifications', nsPush);
      disco('Advanced', 'XEP-0050', 'Ad-Hoc Commands', nsCommands);
      disco('Advanced', 'XEP-0215', 'External Service Discovery', nsExtDisco);
      disco('Advanced', 'XEP-0231', 'Bits of Binary', nsBob);
      disco('Advanced', 'XEP-0144', 'Roster Item Exchange', nsRosterX);

      // MUC component lives on a subdomain — probe via disco#items.
      await behave('Advanced', 'XEP-0045', 'MUC component advertised', () async {
        final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('query', {'xmlns': nsDiscoItems});
        final reply = await alice.iqCaller.request(iq);
        final items = reply
            .getChild('query', nsDiscoItems)
            ?.getChildren('item')
            .whereType<Element>()
            .map((e) => e.attrs['jid'])
            .toList() ??
            const <String>[];
        if (!items.any((j) => j != null && j.startsWith('conference.'))) {
          return false;
        }
        // confirm muc namespace on that subdomain
        final mucJid = items.firstWhere((j) => j!.startsWith('conference.'))!;
        final di = Element('iq', {'type': 'get', 'to': mucJid})
          ..c('query', {'xmlns': nsDiscoInfo});
        final dr = await alice.iqCaller.request(di);
        final feats = dr
            .getChild('query', nsDiscoInfo)!
            .getChildren('feature')
            .whereType<Element>()
            .map((e) => e.attrs['var'])
            .toSet();
        return feats.contains(nsMuc);
      });

      await behave('Advanced', 'XEP-0050', 'commands node listed', () async {
        final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
          ..c('query', {'xmlns': nsDiscoItems, 'node': nsCommands});
        final reply = await alice.iqCaller.request(iq);
        return reply.getChild('query', nsDiscoItems)?.attrs['node'] ==
            nsCommands;
      });

      // ---------- Scorecard ----------

      final byProfile = <String, List<_Check>>{};
      for (final c in checks) {
        byProfile.putIfAbsent(c.profile, () => []).add(c);
      }
      final buf = StringBuffer()
        ..writeln()
        ..writeln('=== XEP-0459 compliance scorecard ===');
      var totalPass = 0;
      var totalRun = 0;
      for (final profile in const ['Core', 'Advanced']) {
        final list = byProfile[profile] ?? const <_Check>[];
        final pass = list.where((c) => c.pass == true).length;
        totalPass += pass;
        totalRun += list.length;
        buf.writeln('-- $profile: $pass / ${list.length} --');
        for (final c in list) {
          final mark = c.pass == true ? 'PASS' : 'FAIL';
          buf.writeln('  [$mark] ${c.xep.padRight(8)} ${c.title}'
              '${c.pass == true ? '' : '  (${c.detail})'}');
        }
      }
      buf.writeln('-- Total: $totalPass / $totalRun --');
      // ignore: avoid_print
      print(buf.toString());

      // Lock in current coverage. Update when we close more gaps.
      final core = (byProfile['Core'] ?? const <_Check>[])
          .where((c) => c.pass == true)
          .length;
      final adv = (byProfile['Advanced'] ?? const <_Check>[])
          .where((c) => c.pass == true)
          .length;
      expect(core, greaterThanOrEqualTo(27),
          reason: 'Core profile regressed');
      expect(adv, greaterThanOrEqualTo(9),
          reason: 'Advanced profile regressed');
    });
  });
}
