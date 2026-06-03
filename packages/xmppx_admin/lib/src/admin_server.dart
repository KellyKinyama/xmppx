import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Lightweight HTTP+JSON administration endpoint for an [Server].
///
/// All routes except `/api/health` require a `Authorization: Bearer <token>`
/// header. Bind to `127.0.0.1` (the default) in production and front it with
/// a TLS-terminating reverse proxy.
///
/// Routes:
///   GET    /api/health                 → {ok:true}
///   GET    /api/info                   → server snapshot
///   GET    /api/users                  → {users:[{user}]}
///   POST   /api/users   {user,password}→ 201 / 409
///   DELETE /api/users/{user}           → 204 / 404
///   GET    /api/sessions               → {sessions:[…]}
///   GET    /api/rooms                  → {rooms:[…]} (only if mucService set)
///   POST   /api/messages {from,to,body}→ 202 (server-injected chat message)
class AdminHttpServer {
  AdminHttpServer({required this.server, required this.token});

  final Server server;
  final String token;

  HttpServer? _http;

  int get port => _http?.port ?? 0;
  bool get isListening => _http != null;

  Future<void> listen({String host = '127.0.0.1', int port = 0}) async {
    if (_http != null) {
      throw StateError('AdminHttpServer already listening on ${_http!.port}');
    }
    final http = await HttpServer.bind(host, port);
    _http = http;
    http.listen(_dispatch);
  }

  Future<void> close() async {
    final h = _http;
    _http = null;
    if (h != null) await h.close(force: true);
  }

  Future<void> _dispatch(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (path == '/api/health' && req.method == 'GET') {
        return _json(req, 200, {'ok': true});
      }
      if (!_authorized(req)) {
        req.response.headers
            .set('WWW-Authenticate', 'Bearer realm="xmppx_admin"');
        return _json(req, 401, {'error': 'unauthorized'});
      }
      switch ('${req.method} $path') {
        case 'GET /api/info':
          return _info(req);
        case 'GET /api/users':
          return _listUsers(req);
        case 'POST /api/users':
          return _createUser(req);
        case 'GET /api/sessions':
          return _listSessions(req);
        case 'GET /api/rooms':
          return _listRooms(req);
        case 'POST /api/messages':
          return _sendMessage(req);
      }
      if (req.method == 'DELETE' && path.startsWith('/api/users/')) {
        return _deleteUser(req, Uri.decodeComponent(path.substring(11)));
      }
      return _json(req, 404, {'error': 'not_found'});
    } catch (e) {
      return _json(req, 500, {'error': 'internal', 'message': '$e'});
    }
  }

  bool _authorized(HttpRequest req) {
    final h = req.headers.value(HttpHeaders.authorizationHeader);
    if (h == null) return false;
    const prefix = 'Bearer ';
    if (!h.startsWith(prefix)) return false;
    final got = h.substring(prefix.length).trim();
    // Constant-time compare to defeat timing oracles.
    if (got.length != token.length) return false;
    var diff = 0;
    for (var i = 0; i < got.length; i++) {
      diff |= got.codeUnitAt(i) ^ token.codeUnitAt(i);
    }
    return diff == 0;
  }

  void _info(HttpRequest req) {
    final muc = server.mucService;
    _json(req, 200, {
      'domain': server.domain,
      'startedAt': server.startedAt.toUtc().toIso8601String(),
      'uptimeSeconds': DateTime.now().difference(server.startedAt).inSeconds,
      'listening': server.isListening,
      'port': server.port,
      'sessionCount': server.sessions.length,
      'userCount': server.userStore.listUsers().length,
      'roomCount': muc?.roomCount ?? 0,
    });
  }

  void _listUsers(HttpRequest req) {
    final users = server.userStore.listUsers().toList()..sort();
    _json(req, 200, {
      'users': [
        for (final u in users) {'user': u, 'jid': '$u@${server.domain}'},
      ],
    });
  }

  Future<void> _createUser(HttpRequest req) async {
    final body = await _readJson(req);
    if (body == null) return _json(req, 400, {'error': 'bad_json'});
    final user = body['user'];
    final password = body['password'];
    if (user is! String || user.isEmpty || password is! String) {
      return _json(req, 400, {'error': 'missing_fields'});
    }
    final ok = server.userStore.register(user, password);
    if (!ok) return _json(req, 409, {'error': 'conflict'});
    _json(req, 201, {'user': user, 'jid': '$user@${server.domain}'});
  }

  void _deleteUser(HttpRequest req, String user) {
    final ok = server.userStore.deleteUser(user);
    if (!ok) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    req.response.statusCode = 204;
    req.response.close();
  }

  void _listSessions(HttpRequest req) {
    final out = <Map<String, Object?>>[];
    for (final s in server.sessions) {
      final j = s.boundJid;
      if (j == null) continue;
      out.add({
        'jid': j.toString(),
        'csiActive': s.csiActive,
        'smEnabled': s.smEnabled,
        'smResumable': s.smResumable,
      });
    }
    _json(req, 200, {'sessions': out});
  }

  void _listRooms(HttpRequest req) {
    final muc = server.mucService;
    if (muc == null) return _json(req, 200, {'rooms': const []});
    final out = <Map<String, Object?>>[];
    for (final r in muc.roomJids) {
      out.add({
        'jid': r,
        'occupants': muc.occupantsOf(r).toList(),
        'subject': muc.subjectOf(r),
      });
    }
    _json(req, 200, {'rooms': out});
  }

  Future<void> _sendMessage(HttpRequest req) async {
    final body = await _readJson(req);
    if (body == null) return _json(req, 400, {'error': 'bad_json'});
    final from = body['from'];
    final to = body['to'];
    final text = body['body'];
    if (from is! String || to is! String || text is! String) {
      return _json(req, 400, {'error': 'missing_fields'});
    }
    final fromJid = parseJid(from);
    final msg = Element('message', {
      'type': (body['type'] as String?) ?? 'chat',
      'from': from,
      'to': to,
    });
    msg.c('body').t(text);
    server.inject(msg, fromJid);
    req.response.statusCode = 202;
    await req.response.close();
  }

  Future<Map<String, Object?>?> _readJson(HttpRequest req) async {
    try {
      final bytes = await req.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      if (bytes.isEmpty) return null;
      final v = jsonDecode(utf8.decode(bytes));
      return v is Map<String, Object?> ? v : null;
    } catch (_) {
      return null;
    }
  }

  void _json(HttpRequest req, int status, Object body) {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    req.response.close();
  }
}
