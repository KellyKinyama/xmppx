// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C99 admin /metrics endpoints.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_admin/xmppx_admin.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'example.com';
const _token = 'secret-token-c99';

Future<({Server server, AdminHttpServer admin})> _boot() async {
  final server = Server(
    domain: _domain,
    userStore: UserStore.inMemory({'alice': 'pw1'}),
    mucService: MucService(host: 'conference.$_domain'),
  );
  await server.listen(host: '127.0.0.1', port: 0);
  final admin = AdminHttpServer(server: server, token: _token);
  await admin.listen();
  return (server: server, admin: admin);
}

Future<HttpClientResponse> _get(
  AdminHttpServer admin,
  String path, {
  String? token,
}) async {
  final cli = HttpClient();
  final req = await cli.openUrl(
    'GET',
    Uri.parse('http://127.0.0.1:${admin.port}$path'),
  );
  if (token != null) {
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  return req.close();
}

void main() {
  group('xmppx_admin C99 metrics', () {
    late Server server;
    late AdminHttpServer admin;

    tearDown(() async {
      await admin.close();
      await server.close();
    });

    test('GET /metrics is open and returns Prometheus text', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final r = await _get(admin, '/metrics');
      expect(r.statusCode, 200);
      expect(
        r.headers.contentType?.mimeType,
        'text/plain',
      );
      final body = await r.transform(utf8.decoder).join();

      expect(body, contains('# TYPE xmppx_uptime_seconds gauge'));
      expect(body, contains('# TYPE xmppx_sessions gauge'));
      expect(body, contains('# TYPE xmppx_drops_total counter'));
      // Initial counters are zero.
      expect(body, contains(RegExp(r'^xmppx_drops_total 0$', multiLine: true)));
      expect(
        body,
        contains(RegExp(r'^xmppx_rate_limit_total 0$', multiLine: true)),
      );
    });

    test('GET /api/metrics requires bearer token', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final bad = await _get(admin, '/api/metrics');
      expect(bad.statusCode, 401);
      await bad.transform(utf8.decoder).join();

      final ok = await _get(admin, '/api/metrics', token: _token);
      expect(ok.statusCode, 200);
      final body =
          jsonDecode(await ok.transform(utf8.decoder).join())
              as Map<String, Object?>;
      expect(body['xmppx_users'], 1);
      expect(body['xmppx_sessions'], 0);
      expect(body['xmppx_drops_total'], 0);
      expect(body['xmppx_uptime_seconds'], isA<num>());
    });

    test('counters increment on drop and rate-limit events', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      // Simulate three drops and one rate-limit via the public event bus.
      server.events.emit('drop', null);
      server.events.emit('drop', null);
      server.events.emit('drop', null);
      server.events.emit('rate-limit', '10.0.0.1');

      // Real session also increments xmppx_sessions.
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      await c
          .start(jid: parseJid('alice@$_domain/m1'), password: 'pw1')
          .timeout(const Duration(seconds: 5));

      final r = await _get(admin, '/api/metrics', token: _token);
      final body =
          jsonDecode(await r.transform(utf8.decoder).join())
              as Map<String, Object?>;
      expect(body['xmppx_drops_total'], 3);
      expect(body['xmppx_rate_limit_total'], 1);
      expect(body['xmppx_sessions'], 1);

      await c.stop();
    });

    test('log events increment xmppx_log_total', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      // The /log event payload type doesn't matter for the counter:
      // the ctor self-subscription ticks on every emit.
      server.events.emit('log', Element('log'));
      server.events.emit('log', Element('log'));

      final r = await _get(admin, '/api/metrics', token: _token);
      final body =
          jsonDecode(await r.transform(utf8.decoder).join())
              as Map<String, Object?>;
      expect(body['xmppx_log_total'], 2);
    });
  });
}
