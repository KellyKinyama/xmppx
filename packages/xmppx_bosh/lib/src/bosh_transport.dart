import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String nsBosh = 'http://jabber.org/protocol/httpbind';
const String nsXbosh = 'urn:xmpp:xbosh';
const String _nsStreams = 'http://etherx.jabber.org/streams';

/// A [Transport] that speaks BOSH (XEP-0124/0206) on the server side.
///
/// Each HTTP POST body is parsed and its children are forwarded to the
/// `ServerStream` as if they had arrived on a TCP socket. Outbound stanzas
/// written by `ServerStream` are buffered and flushed in the response body
/// of the next pending request (or a held long-poll once data is available
/// or `wait` elapses).
class BoshTransport implements Transport {
  BoshTransport({
    required this.sid,
    required this.domain,
    this.wait = const Duration(seconds: 60),
    this.hold = 1,
    bool isSecure = false,
  }) : _isSecure = isSecure {
    _wireOutParser();
  }

  final String sid;
  final String domain;
  final Duration wait;
  final int hold;
  final bool _isSecure;

  final _incoming = StreamController<List<int>>();
  final _done = Completer<void>();

  Parser _outParser = Parser();
  Map<String, String>? _streamOpenAttrs;
  bool _streamOpenedClient = false;
  bool _firstResponseSent = false;
  final List<Element> _outQueue = [];
  bool _streamClosedByServer = false;

  HttpRequest? _held;
  Timer? _waitTimer;
  bool _closed = false;
  bool _flushScheduled = false;

  void _wireOutParser() {
    _outParser.onStart = (Element root) {
      _streamOpenAttrs ??= Map<String, String>.of(root.attrs);
    };
    _outParser.onElement = (Element el) {
      _outQueue.add(el);
      _scheduleFlush();
    };
    _outParser.onEnd = () {
      _outParser = Parser();
      _wireOutParser();
      _scheduleFlush();
    };
    _outParser.onError = (e) {
      _incoming.addError(e);
    };
  }

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  bool get isSecure => _isSecure;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> add(List<int> bytes) async {
    if (_closed) return;
    _outParser.write(utf8.decode(bytes));
  }

  @override
  Future<void> endOutput() async {
    // BOSH terminates via [close].
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _streamClosedByServer = true;
    _flushNow(terminate: true);
    if (!_done.isCompleted) _done.complete();
    await _incoming.close();
  }

  /// Called by [BoshService] when an HTTP POST arrives for this session.
  void handleBody(HttpRequest req, Element body) {
    if (!_streamOpenedClient) {
      _streamOpenedClient = true;
      _pushStreamOpen(body);
    } else if (body.attrs['xmpp:restart'] == 'true') {
      // After SASL success the ServerStream has already reset its parser
      // and is awaiting a fresh stream header. Do NOT emit </stream:stream>
      // here — it would error against an empty parser. Just push a new open.
      _streamOpenAttrs = null;
      _firstResponseSent = false;
      // The server will likewise emit a brand-new <stream:stream> response
      // header without closing the previous root, so reset our outbound
      // parser to accept a fresh root.
      _outParser = Parser();
      _wireOutParser();
      _pushStreamOpen(body);
    }

    for (final child in body.children) {
      _incoming.add(utf8.encode(child.toString()));
    }

    final terminating = body.attrs['type'] == 'terminate';
    if (terminating) {
      _incoming.add(utf8.encode('</stream:stream>'));
    }

    _replaceHeld(req, terminate: terminating);
  }

  void _pushStreamOpen(Element body) {
    final to = body.attrs['to'] ?? domain;
    final lang = body.attrs['xml:lang'];
    final hdr = StringBuffer()
      ..write('<?xml version="1.0"?>')
      ..write('<stream:stream xmlns="jabber:client" xmlns:stream="')
      ..write(_nsStreams)
      ..write('" version="1.0" to="')
      ..write(_xmlAttr(to))
      ..write('"');
    if (lang != null) {
      hdr.write(' xml:lang="${_xmlAttr(lang)}"');
    }
    hdr.write('>');
    _incoming.add(utf8.encode(hdr.toString()));
  }

  void _replaceHeld(HttpRequest req, {bool terminate = false}) {
    if (_held != null) {
      _respond(_held!, _emptyBodyXml());
      _waitTimer?.cancel();
      _waitTimer = null;
    }
    _held = req;
    _flushNow(terminate: terminate);
    if (_held != null && !terminate) {
      _waitTimer = Timer(wait, () {
        if (_held != null) {
          _respond(_held!, _emptyBodyXml());
          _held = null;
        }
      });
    }
  }

  void _scheduleFlush() {
    if (_flushScheduled) return;
    _flushScheduled = true;
    scheduleMicrotask(() {
      _flushScheduled = false;
      _flushNow();
    });
  }

  void _flushNow({bool terminate = false}) {
    if (_held == null) return;
    final terminateNow = terminate || _streamClosedByServer;
    if (!terminateNow && _outQueue.isEmpty) return;
    if (!_firstResponseSent && _streamOpenAttrs == null && !terminateNow) {
      return;
    }

    final stanzas = _outQueue.toList();
    _outQueue.clear();

    final body = _wrapBody(stanzas, terminate: terminateNow);
    _respond(_held!, body);
    _held = null;
    _waitTimer?.cancel();
    _waitTimer = null;
  }

  String _wrapBody(List<Element> stanzas, {bool terminate = false}) {
    final attrs = StringBuffer();
    if (!_firstResponseSent && _streamOpenAttrs != null) {
      attrs.write(' sid="${_xmlAttr(sid)}"');
      attrs.write(' wait="${wait.inSeconds}"');
      attrs.write(' hold="$hold"');
      attrs.write(' requests="2"');
      attrs.write(' inactivity="60"');
      attrs.write(' polling="0"');
      attrs.write(' ver="1.6"');
      attrs.write(' xmpp:version="1.0"');
      attrs.write(' xmlns:xmpp="$nsXbosh"');
      attrs.write(' xmlns:stream="$_nsStreams"');
      final from = _streamOpenAttrs!['from'];
      if (from != null) attrs.write(' from="${_xmlAttr(from)}"');
      final id = _streamOpenAttrs!['id'];
      if (id != null) attrs.write(' authid="${_xmlAttr(id)}"');
      _firstResponseSent = true;
    } else if (_firstResponseSent) {
      // After restart, the new stream:open carries a new id we surface again.
      final id = _streamOpenAttrs?['id'];
      if (id != null) attrs.write(' authid="${_xmlAttr(id)}"');
    }
    if (terminate) attrs.write(' type="terminate"');

    final payload = stanzas.map((e) => e.toString()).join();
    return '<body xmlns="$nsBosh"$attrs>$payload</body>';
  }

  void _respond(HttpRequest req, String body) {
    final r = req.response;
    r.statusCode = 200;
    r.headers.contentType = ContentType.parse('text/xml; charset=utf-8');
    r.headers.add('Access-Control-Allow-Origin', '*');
    r.headers.add('Access-Control-Allow-Headers', 'Content-Type');
    r.write(body);
    r.close();
  }

  String _emptyBodyXml() => '<body xmlns="$nsBosh"/>';

  static String _xmlAttr(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('"', '&quot;');
}
