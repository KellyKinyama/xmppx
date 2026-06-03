import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_xml/xmppx_xml.dart';

import 'bosh_transport.dart' show nsBosh, nsXbosh;

/// Minimal BOSH client helper. Intended for tests and simple integrations;
/// does not implement full RFC ack/window/polling logic. Each call POSTs
/// a single body and awaits the matching response body.
class BoshClient {
  BoshClient(this.endpoint, {HttpClient? httpClient})
      : _http = httpClient ?? HttpClient();

  final Uri endpoint;
  final HttpClient _http;
  String? sid;
  int _rid = 1000 + DateTime.now().millisecondsSinceEpoch % 1000;

  /// Open a new BOSH session. Returns the initial response body (which
  /// carries the assigned `sid` plus the initial `<stream:features/>`).
  Future<Element> sessionCreate({
    required String to,
    Duration wait = const Duration(seconds: 60),
    int hold = 1,
    String? lang,
  }) async {
    final body = Element('body', {
      'xmlns': nsBosh,
      'rid': '${++_rid}',
      'to': to,
      'wait': '${wait.inSeconds}',
      'hold': '$hold',
      'ver': '1.6',
      'xmpp:version': '1.0',
      'xmlns:xmpp': nsXbosh,
    });
    if (lang != null) body.attrs['xml:lang'] = lang;
    final resp = await _post(body);
    sid = resp.attrs['sid'];
    return resp;
  }

  /// POST a body carrying [stanzas] as children. Optionally request a
  /// stream restart (after SASL success) or terminate the session.
  Future<Element> send(
    List<Element> stanzas, {
    bool restart = false,
    bool terminate = false,
  }) async {
    final body = Element('body', {
      'xmlns': nsBosh,
      'rid': '${++_rid}',
      'sid': sid!,
    });
    if (restart) {
      body.attrs['xmpp:restart'] = 'true';
      body.attrs['xmlns:xmpp'] = nsXbosh;
    }
    if (terminate) body.attrs['type'] = 'terminate';
    for (final s in stanzas) {
      body.appendChild(s);
    }
    return _post(body);
  }

  /// Send an empty body (long-poll) and return whatever the server holds.
  Future<Element> poll() => send(const []);

  void close() => _http.close(force: true);

  Future<Element> _post(Element body) async {
    final req = await _http.postUrl(endpoint);
    req.headers.contentType =
        ContentType.parse('text/xml; charset=utf-8');
    final bytes = utf8.encode(body.toString());
    req.contentLength = bytes.length;
    req.add(bytes);
    final resp = await req.close();
    final text = await resp.transform(utf8.decoder).join();
    final parsed = _parseSingle(text);
    if (parsed == null) {
      throw StateError('BOSH: empty/invalid response: $text');
    }
    return parsed;
  }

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
