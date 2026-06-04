// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// C39k: XEP-0156 host-meta.json discovery resolves the XEP-0467 QUIC
// endpoint, and `XmppQuicClient.discoverAndConnect` walks the full
// path: HTTPS lookup → UDP/QUIC dial → working Client.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_quic/xmppx_quic.dart';
import 'package:xmppx_server/xmppx_server.dart';

/// Locate the shared self-signed cert+key bundle (lives in
/// packages/xmppx_server/test/certs) regardless of whether the test
/// runner CWD is the package or the monorepo root.
String _certDir() {
  for (final p in const [
    '../xmppx_server/test/certs',
    'packages/xmppx_server/test/certs',
    'test/certs',
  ]) {
    if (Directory(p).existsSync()) return p;
  }
  throw StateError('xmppx_server test certs not found from ${Directory.current.path}');
}

void main() {
  group('XEP-0156 host-meta.json discovery', () {
    late HttpServer http;
    late int quicPort;
    Map<String, Object?>? hostMeta;

    setUp(() async {
      final ctx = SecurityContext(withTrustedRoots: false)
        ..useCertificateChain('${_certDir()}/cert.pem')
        ..usePrivateKey('${_certDir()}/key.pem');
      http = await HttpServer.bindSecure('127.0.0.1', 0, ctx);
      http.listen((req) async {
        if (req.uri.path == '/.well-known/host-meta.json' &&
            hostMeta != null) {
          req.response.headers.contentType = ContentType('application', 'json');
          req.response.write(jsonEncode(hostMeta));
        } else {
          req.response.statusCode = 404;
        }
        await req.response.close();
      });
    });

    tearDown(() async {
      await http.close(force: true);
    });

    HttpClient trustingClient() => HttpClient()
      ..badCertificateCallback = (_, __, ___) => true;

    test('returns null when no host-meta is published', () async {
      hostMeta = null;
      final ep = await discoverQuicEndpoint(
        '127.0.0.1',
        httpsPort: http.port,
        client: trustingClient(),
      );
      expect(ep, isNull);
    });

    test('parses a quic alt-connection link', () async {
      hostMeta = {
        'links': [
          {
            'rel': 'urn:xmpp:alt-connections:quic',
            'href': 'udp://127.0.0.1:5443',
          },
        ],
      };
      final ep = await discoverQuicEndpoint(
        '127.0.0.1',
        httpsPort: http.port,
        client: trustingClient(),
      );
      expect(ep, isNotNull);
      expect(ep!.host, '127.0.0.1');
      expect(ep.port, 5443);
    });

    test('end-to-end: discover -> dial -> PLAIN auth + bind', () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
      );
      final listener = await XmppQuicServer.bind(server, port: 0);
      addTearDown(() async {
        await listener.close();
        await server.close();
      });
      quicPort = listener.port;

      hostMeta = {
        'links': [
          {
            'rel': 'urn:xmpp:alt-connections:quic',
            'href': 'udp://127.0.0.1:$quicPort',
          },
        ],
      };

      final ep = await discoverQuicEndpoint(
        '127.0.0.1',
        httpsPort: http.port,
        client: trustingClient(),
      );
      expect(ep, isNotNull);
      expect(ep!.port, quicPort);

      // Re-use the discovered endpoint directly (the bundled
      // `discoverAndConnect` factory assumes vanilla HTTPS on :443,
      // which the test fixture cannot supply).
      final client = await XmppQuicClient.connect(
        host: ep.host,
        port: ep.port,
        sniHostname: 'localhost',
      );
      addTearDown(
        () => client.stop(timeout: const Duration(milliseconds: 200)),
      );

      final jid = await client
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 10));
      expect(jid.local, 'alice');
      expect(client.connection.state.name, 'online');
    });
  });
}
