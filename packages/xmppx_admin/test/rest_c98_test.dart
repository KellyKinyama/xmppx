// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C98 REST admin API extensions: password update, enable/
// disable, roster CRUD, session kick, broadcast.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_admin/xmppx_admin.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _domain = 'example.com';
const _token = 'secret-token-c98';

Future<({Server server, AdminHttpServer admin})> _boot() async {
  final server = Server(
    domain: _domain,
    userStore:
        UserStore.inMemory({'alice': 'pw1', 'bob': 'pw2', 'carol': 'pw3'}),
  );
  await server.listen(host: '127.0.0.1', port: 0);
  final admin = AdminHttpServer(server: server, token: _token);
  await admin.listen();
  return (server: server, admin: admin);
}

Future<Client> _bind(Server server, String jid, String pw) async {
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
}) async {
  final cli = HttpClient();
  final req = await cli.openUrl(
    method,
    Uri.parse('http://127.0.0.1:${admin.port}$path'),
  );
  req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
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
  group('xmppx_admin REST C98', () {
    late Server server;
    late AdminHttpServer admin;

    tearDown(() async {
      await admin.close();
      await server.close();
    });

    test('PUT /api/users/{user} changes password', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final r = await _req(admin, 'PUT', '/api/users/alice',
          body: {'password': 'pw1-new'});
      expect(r.statusCode, 200);
      await _json(r);

      // Old password should now be rejected.
      Object? bindErr;
      try {
        final c = await _bind(server, 'alice@$_domain/x', 'pw1');
        await c.stop();
      } catch (e) {
        bindErr = e;
      }
      expect(bindErr, isNotNull);

      // New password should work.
      final ok = await _bind(server, 'alice@$_domain/y', 'pw1-new');
      await ok.stop();

      // 404 for unknown user.
      final r2 = await _req(admin, 'PUT', '/api/users/ghost',
          body: {'password': 'x'});
      expect(r2.statusCode, 404);
      await _json(r2);
    });

    test('disable/enable kicks sessions and toggles auth', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final bob = await _bind(server, 'bob@$_domain/r1', 'pw2');

      var r = await _req(admin, 'POST', '/api/users/bob/disable');
      expect(r.statusCode, 200);
      final body = await _json(r);
      expect(body['disabled'], true);
      expect(body['closedSessions'], 1);

      // Wait until the server has actually torn the session down.
      for (var i = 0; i < 40 && server.sessions.isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(server.sessions, isEmpty);
      await bob.stop();

      // Re-auth blocked while disabled.
      Object? err;
      try {
        final c = await _bind(server, 'bob@$_domain/r2', 'pw2');
        await c.stop();
      } catch (e) {
        err = e;
      }
      expect(err, isNotNull);

      // Re-enable.
      r = await _req(admin, 'POST', '/api/users/bob/enable');
      expect(r.statusCode, 200);
      expect((await _json(r))['disabled'], false);

      final ok = await _bind(server, 'bob@$_domain/r3', 'pw2');
      await ok.stop();
    });

    test('roster CRUD: list / put / delete', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      // Empty initially.
      var r = await _req(admin, 'GET', '/api/users/alice/roster');
      expect(r.statusCode, 200);
      var body = await _json(r);
      expect(body['items'], isEmpty);

      // Add bob.
      r = await _req(
        admin,
        'PUT',
        '/api/users/alice/roster/bob%40$_domain',
        body: {
          'name': 'Bobby',
          'subscription': 'both',
          'groups': ['friends'],
        },
      );
      expect(r.statusCode, 200);
      expect((await _json(r))['subscription'], 'both');

      r = await _req(admin, 'GET', '/api/users/alice/roster');
      body = await _json(r);
      final items = (body['items'] as List).cast<Map>();
      expect(items.length, 1);
      expect(items.single['jid'], 'bob@$_domain');
      expect(items.single['name'], 'Bobby');
      expect(items.single['subscription'], 'both');
      expect(items.single['groups'], ['friends']);

      // Delete.
      r = await _req(
          admin, 'DELETE', '/api/users/alice/roster/bob%40$_domain');
      expect(r.statusCode, 204);
      await r.drain<void>();

      r = await _req(
          admin, 'DELETE', '/api/users/alice/roster/bob%40$_domain');
      expect(r.statusCode, 404);
      await _json(r);

      r = await _req(admin, 'GET', '/api/users/alice/roster');
      expect(((await _json(r))['items'] as List), isEmpty);

      // 404 for unknown owner.
      r = await _req(admin, 'GET', '/api/users/ghost/roster');
      expect(r.statusCode, 404);
      await _json(r);
    });

    test('DELETE /api/sessions/{jid} kicks all live streams', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final c1 = await _bind(server, 'alice@$_domain/r1', 'pw1');
      final c2 = await _bind(server, 'alice@$_domain/r2', 'pw1');

      final r = await _req(
          admin, 'DELETE', '/api/sessions/alice%40$_domain?reason=conflict');
      expect(r.statusCode, 200);
      final body = await _json(r);
      expect(body['closed'], 2);

      for (var i = 0; i < 40 && server.sessions.isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(server.sessions, isEmpty);
      await c1.stop();
      await c2.stop();
    });

    test('POST /api/broadcast delivers to every bound bare JID', () async {
      final boot = await _boot();
      server = boot.server;
      admin = boot.admin;

      final alice = await _bind(server, 'alice@$_domain/a', 'pw1');
      final bob = await _bind(server, 'bob@$_domain/b', 'pw2');
      final aGot = Completer<Element>();
      final bGot = Completer<Element>();
      alice.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'maintenance' &&
            !aGot.isCompleted) {
          aGot.complete(e);
        }
      });
      bob.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChildText('body') == 'maintenance' &&
            !bGot.isCompleted) {
          bGot.complete(e);
        }
      });

      final r = await _req(admin, 'POST', '/api/broadcast',
          body: {'body': 'maintenance', 'type': 'headline'});
      expect(r.statusCode, 200);
      final body = await _json(r);
      expect(body['delivered'], 2);

      final a = await aGot.future.timeout(const Duration(seconds: 2));
      final b = await bGot.future.timeout(const Duration(seconds: 2));
      expect(a.attrs['type'], 'headline');
      expect(b.attrs['type'], 'headline');

      await alice.stop();
      await bob.stop();
    });
  });
}
