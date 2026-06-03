import 'dart:async';
import 'dart:convert';

import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'stream_error.dart';
import 'transport.dart';

/// Connection lifecycle states. Order is the canonical client progression.
enum ConnState {
  offline,
  connected,
  opening,
  open,
  online,
  closing,
  closed,
  disconnected,
}

/// Default XMPP client stream namespace.
const String _nsJabberStream = 'http://etherx.jabber.org/streams';

/// Transport-agnostic XMPP stream FSM.
///
/// Events on the embedded [Emitter] (`events`):
///
/// | event       | payload                | meaning                                |
/// |-------------|------------------------|----------------------------------------|
/// | `status`    | [ConnState], [Object?] | any state transition                   |
/// | named state | optional payload       | also emitted as the state name itself  |
/// | `open`      | [Element] root         | server's stream header received        |
/// | `element`   | [Element]              | every top-level stanza/non-stanza      |
/// | `stanza`    | [Element]              | iq / message / presence                |
/// | `nonza`     | [Element]              | everything else                        |
/// | `send`      | [Element]              | after a stanza we wrote leaves         |
/// | `error`     | [Object]               | parser / transport / stream error      |
class Connection {
  Connection({required Transport transport, String namespace = 'jabber:client'})
    : _transport = transport,
      _ns = namespace {
    _attach();
    _setState(ConnState.connected);
  }

  final Transport _transport;
  final String _ns;
  final Emitter events = Emitter();
  Parser _parser = Parser();

  ConnState _state = ConnState.offline;
  ConnState get state => _state;

  JID? jid;
  String? lang;
  String? domain;

  /// Top-level XML element opened on the wire. Used as parent for outgoing
  /// stanzas so their `xmlns` inheritance is correct when serialised.
  Element? _root;

  late StreamSubscription<String> _bytesSub;
  Completer<Element> _openCompleter = Completer<Element>();
  final Completer<void> _endCompleter = Completer<void>();

  Transport get transport => _transport;
  bool get isSecure => _transport.isSecure;

  // -- wiring ---------------------------------------------------------------

  void _attach() {
    _attachParserCallbacks();

    // chunked UTF-8 decoder handles partial code units across chunks.
    // `.cast<List<int>>()` accommodates transports whose streams emit a
    // narrower concrete element type (e.g. dart:io Socket emits Uint8List).
    // A closure (not a direct tear-off) lets `restart()` swap `_parser`.
    _bytesSub = _transport.incoming
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: false))
        .listen(
          (s) => _parser.write(s),
          onError: _onTransportError,
          onDone: _onTransportDone,
        );
  }

  void _attachParserCallbacks() {
    _parser.onStart = _onParserStart;
    _parser.onElement = _onParserElement;
    _parser.onEnd = _onParserEnd;
    _parser.onError = _onParserError;
  }

  void _onParserStart(Element root) {
    _root = root;
    _setState(ConnState.open, root);
    if (!_openCompleter.isCompleted) _openCompleter.complete(root);
    events.emit('open', root);
  }

  void _onParserElement(Element el) {
    if (el.isA('error', _nsJabberStream)) {
      final err = StreamError.fromElement(el);
      events.emit('error', err);
      // Stream errors are unrecoverable per RFC 6120 §4.9.
      disconnect();
      return;
    }
    events.emit('element', el);
    final isStanza =
        el.name == 'iq' || el.name == 'message' || el.name == 'presence';
    events.emit(isStanza ? 'stanza' : 'nonza', el);
  }

  void _onParserEnd() {
    _setState(ConnState.closed);
    if (!_endCompleter.isCompleted) _endCompleter.complete();
  }

  void _onParserError(Object err) {
    events.emit('error', err);
    // bad XML is fatal — see RFC 6120 §4.9.3.1
    disconnect();
  }

  void _onTransportError(Object err, StackTrace st) {
    events.emit('error', err);
  }

  void _onTransportDone() {
    if (_state != ConnState.disconnected) {
      _setState(ConnState.disconnected);
    }
    if (!_openCompleter.isCompleted) {
      _openCompleter.completeError(
        StateError('Transport closed before stream header'),
      );
    }
    if (!_endCompleter.isCompleted) _endCompleter.complete();
  }

  void _setState(ConnState s, [Object? payload]) {
    if (_state == s) return;
    _state = s;
    events.emit('status', s, payload);
    events.emit(s.name, payload);
  }

  // -- subclass hooks -------------------------------------------------------

  /// The root element written to start the stream. Defaults to the
  /// classic-XMPP `<stream:stream>` envelope; override for WebSocket
  /// (`<open xmlns='urn:ietf:params:xml:ns:xmpp-framing'/>`) etc.
  Element headerElement({required String domain, String? lang}) {
    final el = Element('stream:stream', {
      'version': '1.0',
      'xmlns': _ns,
      'xmlns:stream': _nsJabberStream,
      'to': domain,
    });
    if (lang != null) el.attrs['xml:lang'] = lang;
    return el;
  }

  /// Serialise the stream header for writing. Default emits the XML
  /// declaration and the open tag without the auto-close `/>`.
  String header(Element el) => "<?xml version='1.0'?>${el.openTag()}";

  /// The closing footer of the stream.
  String footer() => '</stream:stream>';

  // -- public API -----------------------------------------------------------

  /// Open the XMPP stream by writing the header. Resolves when the peer's
  /// stream header is received.
  Future<Element> open({required String domain, String? lang}) async {
    if (_state != ConnState.connected) {
      throw StateError('open() called in state $_state');
    }
    this.domain = domain;
    this.lang = lang;
    final root = headerElement(domain: domain, lang: lang);
    _root = root;
    _setState(ConnState.opening);
    await _transport.add(utf8.encode(header(root)));
    return _openCompleter.future;
  }

  /// Write a stanza onto the stream.
  Future<void> send(Element stanza) async {
    if (_state == ConnState.closing ||
        _state == ConnState.closed ||
        _state == ConnState.disconnected) {
      throw StateError('Cannot send in state $_state');
    }
    stanza.parent = _root;
    await write(stanza.toString());
    events.emit('send', stanza);
  }

  /// Write many stanzas in one transport batch.
  Future<void> sendMany(Iterable<Element> stanzas) async {
    if (_state == ConnState.closing ||
        _state == ConnState.closed ||
        _state == ConnState.disconnected) {
      throw StateError('Cannot send in state $_state');
    }
    final b = StringBuffer();
    final list = stanzas.toList();
    for (final s in list) {
      s.parent = _root;
      b.write(s.toString());
    }
    await write(b.toString());
    for (final s in list) {
      events.emit('send', s);
    }
  }

  /// Write a raw string (advanced; bypasses the stanza event).
  Future<void> write(String s) async {
    await _transport.add(utf8.encode(s));
  }

  /// Mark `online` (typically after SASL + resource binding).
  void markOnline(JID j) {
    jid = j;
    _setState(ConnState.online, j);
  }

  /// Graceful close: write the stream footer and wait for the peer's reply,
  /// then close the transport. Optional [timeout] bounds the wait.
  Future<void> disconnect({Duration? timeout}) async {
    if (_state == ConnState.disconnected || _state == ConnState.closed) {
      await _transport.close();
      return;
    }
    _setState(ConnState.closing);
    try {
      await _transport.add(utf8.encode(footer()));
    } catch (_) {
      // already broken — fall through to close
    }
    try {
      final f = _endCompleter.future;
      if (timeout != null) {
        await f.timeout(timeout);
      } else {
        await f;
      }
    } catch (_) {
      // ignore — we'll close the transport regardless
    }
    await _transport.close();
    await _bytesSub.cancel();
    if (_state != ConnState.disconnected) _setState(ConnState.disconnected);
  }

  /// Restart the stream (after STARTTLS / SASL). Re-uses the existing
  /// transport: a fresh parser is wired up and the stream header re-sent.
  /// Resolves with the peer's new stream root element.
  Future<Element> restart() async {
    final d = domain;
    if (d == null) {
      throw StateError('restart() before open()');
    }
    // Drop the old parser; install a fresh one. The bytes listener already
    // calls `_parser.write` via a closure so reassignment is enough.
    _parser
      ..onStart = null
      ..onElement = null
      ..onEnd = null
      ..onError = null;
    _parser = Parser();
    _attachParserCallbacks();
    _openCompleter = Completer<Element>();
    _root = null;
    _state = ConnState.connected; // bypass _setState's no-op guard if needed
    return open(domain: d, lang: lang);
  }
}
