@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_sasl_anonymous/xmppx_sasl_anonymous.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Opt-in end-to-end tests that talk to real, public XMPP servers on the
/// open internet. They are skipped unless `XMPPX_E2E_PUBLIC=1`. They
/// also need outbound network and a working DNS / TLS environment.
///
/// Run only this file:
///   dart test packages/xmppx_client/test/public_server_test.dart
///
/// Environment knobs:
///   XMPPX_E2E_PUBLIC=1              required to opt-in to all tests
///   XMPPX_E2E_ANON_HOST=anonymous.at  override anonymous host (default)
///   XMPPX_E2E_HOST, XMPPX_E2E_JID,    optional authenticated test
///   XMPPX_E2E_PASS
void main() {
  final optedIn = Platform.environment['XMPPX_E2E_PUBLIC'] == '1';
  final skipAll = optedIn
      ? null
      : 'set XMPPX_E2E_PUBLIC=1 to run public-server tests';

  group('public XMPP servers',
      skip: skipAll, () {
    test('anonymous: STARTTLS + SASL ANONYMOUS + XEP-0199 ping', () async {
      final host = Platform.environment['XMPPX_E2E_ANON_HOST'] ?? 'anonymous.at';
      final port =
          int.tryParse(Platform.environment['XMPPX_E2E_ANON_PORT'] ?? '') ??
              5222;

      final c = await Client.tcp(host: host, port: port);
      // Force ANONYMOUS by clearing the SCRAM/PLAIN mechs pre-registered
      // by the Client ctor — the picker walks saslFactory.names in
      // registration order, so we want only ANONYMOUS registered.
      c.saslFactory.unregister('SCRAM-SHA-256');
      c.saslFactory.unregister('SCRAM-SHA-1');
      c.saslFactory.unregister('PLAIN');
      registerAnonymous(c.saslFactory);
      addTearDown(() => c.stop(timeout: const Duration(seconds: 2)));

      final bound = await c.start(
        jid: JID(null, host),
        password: '',
        startTls: true,
      );
      expect(bound.domain, host);
      expect(bound.resource, isNotNull);

      final reply = await c.iqCaller.get(
        host,
        Element('ping', {'xmlns': 'urn:xmpp:ping'}),
        timeout: const Duration(seconds: 10),
      );
      // Some servers reply with an empty <iq type='result'/>, others may
      // bounce <service-unavailable/>. Both prove the round-trip works.
      expect(reply, anyOf(isNull, isA<Element>()));
    }, timeout: const Timeout(Duration(seconds: 30)));

    test('authenticated: STARTTLS + SASL + roster get', () async {
      final host = Platform.environment['XMPPX_E2E_HOST'];
      final jidStr = Platform.environment['XMPPX_E2E_JID'];
      final pass = Platform.environment['XMPPX_E2E_PASS'];
      if (host == null || jidStr == null || pass == null) {
        markTestSkipped('set XMPPX_E2E_HOST / _JID / _PASS to run');
        return;
      }
      final port =
          int.tryParse(Platform.environment['XMPPX_E2E_PORT'] ?? '') ?? 5222;

      final c = await Client.tcp(host: host, port: port);
      addTearDown(() => c.stop(timeout: const Duration(seconds: 2)));

      final bound = await c.start(
        jid: parseJid(jidStr),
        password: pass,
        startTls: true,
      );
      expect(bound.local, isNotNull);
      expect(bound.resource, isNotNull);

      final reply = await c.iqCaller.get(
        null,
        Element('query', {'xmlns': 'jabber:iq:roster'}),
        timeout: const Duration(seconds: 10),
      );
      expect(reply, isNotNull);
      expect(reply!.name, 'query');
      expect(reply.getNS(), 'jabber:iq:roster');
    }, timeout: const Timeout(Duration(seconds: 30)));
  });
}
