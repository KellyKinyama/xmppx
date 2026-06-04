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
///   GET    /api/health                              → {ok:true}
///   GET    /metrics                                 → Prometheus text
///   GET    /api/info                                → server snapshot
///   GET    /api/users                               → {users:[…]}
///   POST   /api/users   {user,password}             → 201 / 409
///   PUT    /api/users/{user} {password}             → 200 / 404
///   DELETE /api/users/{user}                        → 204 / 404
///   POST   /api/users/{user}/disable                → 200 / 404
///   POST   /api/users/{user}/enable                 → 200 / 404
///   GET    /api/users/{user}/roster                 → {items:[…]}
///   PUT    /api/users/{user}/roster/{jid} {name?,
///            subscription?, groups?}                → 200
///   DELETE /api/users/{user}/roster/{jid}           → 204 / 404
///   GET    /api/sessions                            → {sessions:[…]}
///   DELETE /api/sessions/{bareJid}?reason=…         → {closed:N}
///   GET    /api/rooms                               → {rooms:[…]}
///   POST   /api/messages {from,to,body}             → 202
///   POST   /api/broadcast {body,type?}              → {delivered:N}
///   GET    /api/metrics                             → counters as JSON
///   GET    /api/audit?type=&limit=                  → recent audit events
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
      if (path == '/metrics' && req.method == 'GET') {
        return _prometheus(req);
      }
      if (!_authorized(req)) {
        req.response.headers.set(
          'WWW-Authenticate',
          'Bearer realm="xmppx_admin"',
        );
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
        case 'POST /api/broadcast':
          return _broadcast(req);
        case 'GET /api/metrics':
          return _metricsJson(req);
        case 'GET /api/audit':
          return _audit(req);
      }
      if (path.startsWith('/api/users/')) {
        final rest = path.substring('/api/users/'.length);
        // Roster sub-resource: /api/users/{user}/roster[/{jid}]
        final rosterIdx = rest.indexOf('/roster');
        if (rosterIdx > 0) {
          final user = Uri.decodeComponent(rest.substring(0, rosterIdx));
          final tail = rest.substring(rosterIdx + '/roster'.length);
          if (tail.isEmpty || tail == '/') {
            if (req.method == 'GET') return _getRoster(req, user);
          } else if (tail.startsWith('/')) {
            final contact = Uri.decodeComponent(tail.substring(1));
            if (req.method == 'PUT') {
              return _putRosterItem(req, user, contact);
            }
            if (req.method == 'DELETE') {
              return _deleteRosterItem(req, user, contact);
            }
          }
          return _json(req, 405, {'error': 'method_not_allowed'});
        }
        if (rest.endsWith('/disable') && req.method == 'POST') {
          final user = Uri.decodeComponent(
            rest.substring(0, rest.length - '/disable'.length),
          );
          return _setDisabled(req, user, true);
        }
        if (rest.endsWith('/enable') && req.method == 'POST') {
          final user = Uri.decodeComponent(
            rest.substring(0, rest.length - '/enable'.length),
          );
          return _setDisabled(req, user, false);
        }
        final user = Uri.decodeComponent(rest);
        if (req.method == 'DELETE') return _deleteUser(req, user);
        if (req.method == 'PUT') return _putUser(req, user);
      }
      if (path.startsWith('/api/sessions/') && req.method == 'DELETE') {
        final jid = Uri.decodeComponent(
          path.substring('/api/sessions/'.length),
        );
        return _kickSessions(req, jid);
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

  Future<void> _putUser(HttpRequest req, String user) async {
    if (!server.userStore.exists(user)) {
      return _json(req, 404, {'error': 'not_found'});
    }
    final body = await _readJson(req);
    if (body == null) return _json(req, 400, {'error': 'bad_json'});
    final password = body['password'];
    if (password is! String || password.isEmpty) {
      return _json(req, 400, {'error': 'missing_fields'});
    }
    final ok = server.userStore.setPassword(user, password);
    if (!ok) return _json(req, 404, {'error': 'not_found'});
    _json(req, 200, {'user': user, 'jid': '$user@${server.domain}'});
  }

  void _setDisabled(HttpRequest req, String user, bool disable) {
    if (!server.userStore.exists(user)) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    final ok = disable
        ? server.userStore.disableUser(user)
        : server.userStore.reenableUser(user);
    if (!ok) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    var closed = 0;
    if (disable) {
      closed = server.kickSessions(
        parseJid('$user@${server.domain}'),
        condition: 'not-authorized',
      );
    }
    _json(req, 200, {
      'user': user,
      'disabled': disable,
      if (disable) 'closedSessions': closed,
    });
  }

  void _getRoster(HttpRequest req, String user) {
    final ownerBare = '$user@${server.domain}';
    if (!server.userStore.exists(user)) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    final items = server.rosterStore.get(ownerBare);
    _json(req, 200, {
      'version': server.rosterStore.version(ownerBare),
      'items': [
        for (final it in items)
          {
            'jid': it.jid.toString(),
            if (it.name != null) 'name': it.name,
            'subscription': it.subscription.wire,
            if (it.askSubscribe) 'ask': 'subscribe',
            if (it.groups.isNotEmpty) 'groups': it.groups,
          },
      ],
    });
  }

  Future<void> _putRosterItem(
    HttpRequest req,
    String user,
    String contact,
  ) async {
    if (!server.userStore.exists(user)) {
      return _json(req, 404, {'error': 'not_found'});
    }
    final body = await _readJson(req);
    if (body == null) return _json(req, 400, {'error': 'bad_json'});
    final ownerBare = '$user@${server.domain}';
    final contactJid = parseJid(contact).bare();
    final name = body['name'];
    final subscriptionRaw = body['subscription'];
    final groupsRaw = body['groups'];
    final sub = subscriptionRaw is String
        ? SubscriptionWire.parse(subscriptionRaw)
        : Subscription.none;
    final groups = groupsRaw is List
        ? groupsRaw.whereType<String>().toList()
        : const <String>[];
    server.rosterStore.put(
      ownerBare,
      RosterItem(
        jid: contactJid,
        name: name is String ? name : null,
        subscription: sub,
        groups: groups,
      ),
    );
    _json(req, 200, {'jid': contactJid.toString(), 'subscription': sub.wire});
  }

  void _deleteRosterItem(HttpRequest req, String user, String contact) {
    if (!server.userStore.exists(user)) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    final ownerBare = '$user@${server.domain}';
    final contactBare = parseJid(contact).bare().toString();
    final ok = server.rosterStore.remove(ownerBare, contactBare);
    if (!ok) {
      _json(req, 404, {'error': 'not_found'});
      return;
    }
    req.response.statusCode = 204;
    req.response.close();
  }

  void _kickSessions(HttpRequest req, String jid) {
    JID bare;
    try {
      bare = parseJid(jid).bare();
    } catch (_) {
      _json(req, 400, {'error': 'bad_jid'});
      return;
    }
    final reason = req.uri.queryParameters['reason'] ?? 'policy-violation';
    final closed = server.kickSessions(bare, condition: reason);
    _json(req, 200, {'jid': bare.toString(), 'closed': closed});
  }

  Future<void> _broadcast(HttpRequest req) async {
    final body = await _readJson(req);
    if (body == null) return _json(req, 400, {'error': 'bad_json'});
    final text = body['body'];
    if (text is! String || text.isEmpty) {
      return _json(req, 400, {'error': 'missing_fields'});
    }
    final type = (body['type'] as String?) ?? 'headline';
    var delivered = 0;
    final seen = <String>{};
    for (final s in server.sessions) {
      final j = s.boundJid;
      if (j == null) continue;
      final bare = j.bare().toString();
      if (!seen.add(bare)) continue;
      final msg = Element('message', {
        'type': type,
        'from': server.domain,
        'to': bare,
      });
      msg.c('body').t(text);
      server.inject(msg, parseJid(server.domain));
      delivered++;
    }
    _json(req, 200, {'delivered': delivered});
  }

  Map<String, num> _metricSnapshot() {
    final uptime = DateTime.now().difference(server.startedAt).inSeconds;
    return {
      'xmppx_uptime_seconds': uptime,
      'xmppx_sessions': server.sessions.length,
      'xmppx_users': server.userStore.listUsers().length,
      'xmppx_rooms': server.mucService?.roomJids.length ?? 0,
      'xmppx_drops_total': server.metrics.dropTotal,
      'xmppx_rate_limit_total': server.metrics.rateLimitTotal,
      'xmppx_log_total': server.metrics.logTotal,
    };
  }

  Future<void> _prometheus(HttpRequest req) async {
    final snap = _metricSnapshot();
    final buf = StringBuffer();
    const types = {
      'xmppx_uptime_seconds': 'gauge',
      'xmppx_sessions': 'gauge',
      'xmppx_users': 'gauge',
      'xmppx_rooms': 'gauge',
      'xmppx_drops_total': 'counter',
      'xmppx_rate_limit_total': 'counter',
      'xmppx_log_total': 'counter',
    };
    for (final entry in snap.entries) {
      buf.writeln('# TYPE ${entry.key} ${types[entry.key]}');
      buf.writeln('${entry.key} ${entry.value}');
    }
    req.response.statusCode = 200;
    req.response.headers.contentType =
        ContentType('text', 'plain', charset: 'utf-8');
    req.response.write(buf.toString());
    await req.response.close();
  }

  void _metricsJson(HttpRequest req) {
    _json(req, 200, _metricSnapshot());
  }

  void _audit(HttpRequest req) {
    final sink = server.auditSink;
    if (sink == null) {
      _json(req, 503, {'error': 'audit_disabled'});
      return;
    }
    final type = req.uri.queryParameters['type'];
    final limitRaw = req.uri.queryParameters['limit'];
    final limit = limitRaw == null ? 100 : int.tryParse(limitRaw) ?? 100;
    final events = sink.recent(type: type, limit: limit);
    _json(req, 200, {
      'count': events.length,
      'events': [for (final e in events) e.toJson()],
    });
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
