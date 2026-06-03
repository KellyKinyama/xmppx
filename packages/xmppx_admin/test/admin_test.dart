// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C43 admin REST API.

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
const _token = 'secret-token-123';

Future<({Server server, AdminHttpServer admin})> _boot({
  MucService? muc,
  Map<String, String> users = const {'alice': 'pw1', 'bob': 'pw2'},
}) async {
  final server = Server(
    domain: _domain,
    userStore: UserStore.inMemory(Map.of(users)),
    mucService: muc,
  );
  await server.listen(host: '127.0.0.1', port: 0);
  final admin = AdminHttpServer(server: server, token: _token);
  await admin.listen();
  return (server: server, admin: admin);
}

Future<Client> _bindUser(Server server, String jid, String pw) async {
  final c = await Client.tcp(host: '127.0.0.1', port: server.port);
  await c
      .start(jid: parseJid(jid), password: pw)
      .timeout(const Duration(seconds: 5));
  return c;
}

Future<HttpClientResponse> _req(
  AdminHttpServer admin,
  String method,
  String path, {
  Object? body,
  String? token = _token,
}) async {
  final cli = HttpClient();
  final req = await cli.openUrl(
    method,
    Uri.parse('http://127.0.0.1:${admin.port}$path'),
  );
  if (token != null) {
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (body != null) {
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
  }
  return req.close();
}

Future<Map<String, Object?>> _json(HttpClientResponse r) async {
  final text = await r.transform(utf8.decoder).join();
  if (text.isEmpty) return const {};
  return jsonDecode(text) as Map<String, Object?>;
}

void main() {
  group('xmppx_admin REST', () {
    late Server server;
    late AdminHttpServer admin;

    tearDown(() async {
      await admin.close();
      await server.close();
    });

    test('health is open; protected routes require bearer token', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final h = await _req(admin, 'GET', '/api/health', token: null);
      expect(h.statusCode, 200);
      expect((await _json(h))['ok'], true);

      final u = await _req(admin, 'GET', '/api/users', token: null);
      expect(u.statusCode, 401);
      await _json(u);

      final bad = await _req(admin, 'GET', '/api/users', token: 'wrong');
      expect(bad.statusCode, 401);
      await _json(bad);

      final ok = await _req(admin, 'GET', '/api/users');
      expect(ok.statusCode, 200);
      await _json(ok);
    });

    test('GET /api/info reports domain, sessions, users, rooms', () async {
      final muc = MucService(host: 'conference.$_domain');
      final boot = await _boot(muc: muc);
      server = boot.server;
      admin = boot.admin;
      muc.registerRoom(
        'lobby@conference.$_domain',
        config: MucRoomConfig(name: 'Lobby', persistent: true),
      );

      final r = await _req(admin, 'GET', '/api/info');
      expect(r.statusCode, 200);
      final body = await _json(r);
      expect(body['domain'], _domain);
      expect(body['userCount'], 2);
      expect(body['roomCount'], 1);
      expect(body['uptimeSeconds'], isA<int>());
      expect(body['listening'], true);
    });

    test('CRUD users (list, create, conflict, delete)', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      var r = await _req(admin, 'GET', '/api/users');
      var body = await _json(r);
      final list = (body['users'] as List).cast<Map>();
      expect(list.map((m) => m['user']).toSet(), {'alice', 'bob'});

      r = await _req(
        admin,
        'POST',
        '/api/users',
        body: {'user': 'carol', 'password': 'pw3'},
      );
      expect(r.statusCode, 201);
      expect((await _json(r))['jid'], 'carol@$_domain');

      r = await _req(
        admin,
        'POST',
        '/api/users',
        body: {'user': 'carol', 'password': 'pw3'},
      );
      expect(r.statusCode, 409);
      await _json(r);

      r = await _req(admin, 'DELETE', '/api/users/bob');
      expect(r.statusCode, 204);
      await r.drain<void>();

      r = await _req(admin, 'DELETE', '/api/users/ghost');
      expect(r.statusCode, 404);
      await _json(r);

      r = await _req(admin, 'GET', '/api/users');
      final remaining = (((await _json(r))['users']) as List).cast<Map>();
      expect(
        remaining.map((m) => m['user']).toSet(),
        {'alice', 'carol'},
      );
    });

    test('GET /api/sessions reflects bound clients', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final alice =
          await _bindUser(server, 'alice@$_domain/admintest', 'pw1');

      final r = await _req(admin, 'GET', '/api/sessions');
      final body = await _json(r);
      final sessions = (body['sessions'] as List).cast<Map>();
      expect(sessions.length, 1);
      expect(
        sessions.single['jid'],
        startsWith('alice@$_domain/'),
      );
      expect(sessions.single['csiActive'], true);

      await alice.stop();
    });

    test('POST /api/messages injects a server-originated chat', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final alice = await _bindUser(server, 'alice@$_domain/a1', 'pw1');
      final got = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && !got.isCompleted) {
          got.complete(e);
        }
      });

      final r = await _req(
        admin,
        'POST',
        '/api/messages',
        body: {
          'from': 'admin@$_domain',
          'to': 'alice@$_domain',
          'body': 'Server maintenance at 22:00 UTC.',
        },
      );
      expect(r.statusCode, 202);
      await r.drain<void>();

      final m = await got.future.timeout(const Duration(seconds: 2));
      expect(m.attrs['from'], 'admin@$_domain');
      expect(
        m.getChildText('body'),
        'Server maintenance at 22:00 UTC.',
      );

      await alice.stop();
    });

    test('GET /api/rooms lists MUC rooms with occupants + subject', () async {
      final muc = MucService(host: 'conference.$_domain');
      final boot = await _boot(muc: muc);
      server = boot.server;
      admin = boot.admin;
      muc.registerRoom(
        'team@conference.$_domain',
        config: MucRoomConfig(name: 'Team', persistent: true),
      );

      final r = await _req(admin, 'GET', '/api/rooms');
      expect(r.statusCode, 200);
      final rooms = (((await _json(r))['rooms']) as List).cast<Map>();
      expect(rooms.length, 1);
      expect(rooms.single['jid'], 'team@conference.$_domain');
      expect(rooms.single['occupants'], isEmpty);
      expect(rooms.single['subject'], '');
    });
  });
}
