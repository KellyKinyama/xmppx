import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'bosh_transport.dart';

/// Routes BOSH HTTP POSTs to per-session [BoshTransport]s and attaches
/// new sessions to the supplied [Server] via `acceptTransport`.
class BoshService {
  BoshService({
    required this.server,
    this.path = '/http-bind',
    this.wait = const Duration(seconds: 60),
    this.hold = 1,
    this.isSecure = false,
  });

  final Server server;
  final String path;
  final Duration wait;
  final int hold;
  final bool isSecure;

  final Map<String, BoshTransport> _sessions = {};
  int _sidCounter = 0;

  Future<void> handle(HttpRequest req) async {
    if (req.method == 'OPTIONS') {
      _cors(req.response);
      req.response.statusCode = 200;
      await req.response.close();
      return;
    }
    if (req.method != 'POST' || req.uri.path != path) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }

    final bytes = await req
        .fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    final text = utf8.decode(bytes);
    final body = _parseSingle(text);
    if (body == null || body.localName != 'body' || body.getNS() != nsBosh) {
      _cors(req.response);
      req.response.statusCode = 400;
      req.response.write(
        '<body xmlns="$nsBosh" type="terminate" condition="bad-request"/>',
      );
      await req.response.close();
      return;
    }

    final sid = body.attrs['sid'];
    if (sid == null) {
      final newSid = _newSid();
      final transport = BoshTransport(
        sid: newSid,
        domain: server.domain,
        wait: wait,
        hold: hold,
        isSecure: isSecure,
      );
      _sessions[newSid] = transport;
      unawaited(transport.done.whenComplete(() => _sessions.remove(newSid)));
      server.acceptTransport(transport);
      transport.handleBody(req, body);
      return;
    }

    final t = _sessions[sid];
    if (t == null) {
      _cors(req.response);
      req.response.statusCode = 404;
      req.response.write(
        '<body xmlns="$nsBosh" type="terminate" condition="item-not-found"/>',
      );
      await req.response.close();
      return;
    }
    t.handleBody(req, body);
  }

  void _cors(HttpResponse r) {
    r.headers.add('Access-Control-Allow-Origin', '*');
    r.headers.add('Access-Control-Allow-Methods', 'POST, OPTIONS');
    r.headers.add('Access-Control-Allow-Headers', 'Content-Type');
  }

  String _newSid() =>
      'bosh-${++_sidCounter}-${DateTime.now().microsecondsSinceEpoch}';

  static Element? _parseSingle(String text) {
    Element? root;
    final kids = <Element>[];
    final p = Parser();
    p.onStart = (Element r) {
      root ??= r;
    };
    p.onElement = (Element el) {
      kids.add(el);
    };
    p.write(text);
    if (root == null) return null;
    for (final c in kids) {
      root!.appendChild(c);
    }
    return root;
  }
}

/// Bind an HTTP(S) server that routes BOSH requests at [path] into [server].
Future<HttpServer> serveBoshXmpp(
  Server server, {
  String host = '0.0.0.0',
  int port = 5280,
  String path = '/http-bind',
  SecurityContext? securityContext,
  Duration wait = const Duration(seconds: 60),
  int hold = 1,
  HttpServer? existing,
}) async {
  final svc = BoshService(
    server: server,
    path: path,
    wait: wait,
    hold: hold,
    isSecure: securityContext != null,
  );
  final http = existing ??
      (securityContext == null
          ? await HttpServer.bind(host, port)
          : await HttpServer.bindSecure(host, port, securityContext));
  http.listen(svc.handle);
  return http;
}
