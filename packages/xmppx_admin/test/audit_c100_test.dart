// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C100 security audit pipeline (AuditSink + /api/audit).

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_admin/xmppx_admin.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';

const _domain = 'example.com';
const _token = 'secret-token-c100';

Future<({Server server, AdminHttpServer admin, AuditSink sink})> _boot({
  AuditSink? sink,
}) async {
  final auditSink = sink ?? AuditSink.inMemory();
  final server = Server(
    domain: _domain,
    userStore: UserStore.inMemory({'alice': 'pw1'}),
    auditSink: auditSink,
  );
  await server.listen(host: '127.0.0.1', port: 0);
  final admin = AdminHttpServer(server: server, token: _token);
  await admin.listen();
  return (server: server, admin: admin, sink: auditSink);
}

Future<HttpClientResponse> _get(
  AdminHttpServer admin,
  String path, {
  String? token = _token,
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
  group('xmppx C100 audit', () {
    late Server server;
    late AdminHttpServer admin;
    late AuditSink sink;
    var booted = false;

    tearDown(() async {
      if (!booted) return;
      booted = false;
      await admin.close();
      await server.close();
    });

    Future<void> boot({AuditSink? s}) async {
      final b = await _boot(sink: s);
      server = b.server;
      admin = b.admin;
      sink = b.sink;
      booted = true;
    }

    test('in-memory ring buffer keeps the last N records', () {
      final s = AuditSink.inMemory(capacity: 3);
      for (var i = 0; i < 5; i++) {
        s.record(
          AuditEvent(timestamp: DateTime.utc(2026, 1, 1, 0, 0, i), type: 'x'),
        );
      }
      final r = s.recent();
      expect(r.length, 3);
      expect(r.first.timestamp.second, 2);
      expect(r.last.timestamp.second, 4);
    });

    test('session bind/unbind feed the audit sink', () async {
      await boot();

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      await c
          .start(jid: parseJid('alice@$_domain/r1'), password: 'pw1')
          .timeout(const Duration(seconds: 5));
      await c.stop();

      for (var i = 0; i < 20; i++) {
        if (sink.recent(type: 'session-unbound').isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      final bound = sink.recent(type: 'session-bound');
      final unbound = sink.recent(type: 'session-unbound');
      expect(bound.length, 1);
      expect(unbound.length, 1);
      expect(bound.single.data, contains('alice@$_domain/'));
    });

    test('GET /api/audit returns recent records, supports type + limit',
        () async {
      await boot();

      server.events.emit('drop', 'stanza-1');
      server.events.emit('drop', 'stanza-2');
      server.events.emit('rate-limit', '10.0.0.5');
      server.events.emit('drop', 'stanza-3');

      var r = await _get(admin, '/api/audit');
      expect(r.statusCode, 200);
      var body = jsonDecode(await r.transform(utf8.decoder).join())
          as Map<String, Object?>;
      expect(body['count'], 4);
      final all = (body['events'] as List).cast<Map>();
      expect(all.map((e) => e['type']).toList(),
          ['drop', 'drop', 'rate-limit', 'drop']);

      r = await _get(admin, '/api/audit?type=drop');
      body = jsonDecode(await r.transform(utf8.decoder).join())
          as Map<String, Object?>;
      expect(body['count'], 3);
      expect(
        ((body['events'] as List).cast<Map>())
            .every((e) => e['type'] == 'drop'),
        isTrue,
      );

      r = await _get(admin, '/api/audit?limit=2');
      body = jsonDecode(await r.transform(utf8.decoder).join())
          as Map<String, Object?>;
      expect(body['count'], 2);
    });

    test('audit endpoint reports 503 when sink is not wired', () async {
      // Server without an auditSink.
      final s = Server(
        domain: _domain,
        userStore: UserStore.inMemory({'alice': 'pw1'}),
      );
      await s.listen(host: '127.0.0.1', port: 0);
      final a = AdminHttpServer(server: s, token: _token);
      await a.listen();
      addTearDown(() async {
        await a.close();
        await s.close();
      });

      final r = await _get(a, '/api/audit');
      expect(r.statusCode, 503);
      final body = jsonDecode(await r.transform(utf8.decoder).join())
          as Map<String, Object?>;
      expect(body['error'], 'audit_disabled');
    });

    test('audit endpoint requires bearer token', () async {
      await boot();

      final r = await _get(admin, '/api/audit', token: null);
      expect(r.statusCode, 401);
      await r.transform(utf8.decoder).join();
    });
  });
}
