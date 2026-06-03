import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const String _nsFraming = 'urn:ietf:params:xml:ns:xmpp-framing';
const String _nsStreams = 'http://etherx.jabber.org/streams';

/// RFC 7395 framing adapter: bridges a [WebSocket] (one XML element per
/// message frame) to a classic [Transport] byte stream, so the existing
/// `ServerStream` / `Connection` see a normal `<stream:stream>` envelope.
///
/// Inbound: `<open xmlns='urn:ietf:params:xml:ns:xmpp-framing' ../>` becomes
/// `<?xml ?><stream:stream xmlns='jabber:client' ...>`; `<close/>` becomes
/// `</stream:stream>`; stanzas pass through verbatim.
///
/// Outbound: a `<stream:stream ...>` open chunk becomes a single `<open/>`
/// frame; `</stream:stream>` becomes a `<close/>` frame; `<stream:features>`
/// / `<stream:error>` are unprefixed and the streams namespace is set on
/// the element directly so each frame is namespace-self-contained.
class WebSocketFramingTransport implements Transport {
  WebSocketFramingTransport(this._ws, {bool isSecure = false})
    : _isSecure = isSecure {
    _wsSub = _ws.listen(
      _onFrame,
      onError: (Object e, StackTrace st) {
        if (!_incoming.isClosed) _incoming.addError(e, st);
      },
      onDone: _onWsDone,
    );
  }

  final WebSocket _ws;
  final bool _isSecure;
  final StreamController<List<int>> _incoming =
      StreamController<List<int>>();
  late final StreamSubscription<dynamic> _wsSub;
  final Completer<void> _done = Completer<void>();

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  @override
  bool get isSecure => _isSecure;

  @override
  Future<void> get done => _done.future;

  // -- inbound ------------------------------------------------------------

  void _onFrame(Object? data) {
    final String s;
    if (data is String) {
      s = data;
    } else if (data is List<int>) {
      s = utf8.decode(data);
    } else {
      return;
    }
    final translated = _translateInbound(s);
    if (translated == null) return;
    _incoming.add(utf8.encode(translated));
  }

  static String? _translateInbound(String frame) {
    final el = _parseOneElement(frame);
    if (el == null) return null;
    if (el.attrs['xmlns'] == _nsFraming) {
      if (el.name == 'open') {
        final attrs = <String, String>{
          'xmlns': 'jabber:client',
          'xmlns:stream': _nsStreams,
          'version': el.attrs['version'] ?? '1.0',
        };
        for (final k in ['to', 'from', 'id', 'xml:lang']) {
          final v = el.attrs[k];
          if (v != null) attrs[k] = v;
        }
        final hdr = Element('stream:stream', attrs);
        return "<?xml version='1.0'?>${hdr.openTag()}";
      }
      if (el.name == 'close') {
        return '</stream:stream>';
      }
    }
    return frame;
  }

  void _onWsDone() {
    // Synthesize end of stream so the upstream parser closes cleanly.
    if (!_incoming.isClosed) {
      try {
        _incoming.add(utf8.encode('</stream:stream>'));
      } catch (_) {}
      unawaited(_incoming.close());
    }
    if (!_done.isCompleted) _done.complete();
  }

  // -- outbound -----------------------------------------------------------

  @override
  Future<void> add(List<int> bytes) async {
    if (_ws.readyState != WebSocket.open) return;
    final raw = utf8.decode(bytes);
    final frame = _translateOutbound(raw);
    if (frame == null || frame.isEmpty) return;
    _ws.add(frame);
  }

  static String? _translateOutbound(String chunk) {
    var s = chunk;
    if (s.startsWith('<?xml')) {
      final idx = s.indexOf('?>');
      if (idx >= 0) s = s.substring(idx + 2);
    }
    s = s.trimLeft();
    if (s.isEmpty) return null;

    if (s.startsWith('</stream:stream>')) {
      return '<close xmlns="$_nsFraming"/>';
    }

    if (s.startsWith('<stream:stream')) {
      final attrs = _parseOpenTagAttrs(s);
      final out = <String, String>{'xmlns': _nsFraming};
      for (final k in ['from', 'to', 'id', 'version', 'xml:lang']) {
        final v = attrs[k];
        if (v != null) out[k] = v;
      }
      out['version'] ??= '1.0';
      return Element('open', out).toString();
    }

    // Rewrite <stream:features>/<stream:error> to be namespace-self-contained.
    if (s.startsWith('<stream:features')) {
      return _stripStreamPrefix(s, 'features');
    }
    if (s.startsWith('<stream:error')) {
      return _stripStreamPrefix(s, 'error');
    }
    return s;
  }

  // visible-for-testing
  static String? translateInboundForTest(String frame) =>
      _translateInbound(frame);
  static String? translateOutboundForTest(String chunk) =>
      _translateOutbound(chunk);

  static String _stripStreamPrefix(String s, String local) {
    final open = '<stream:$local';
    final close = '</stream:$local>';
    var out = s;
    final idx = out.indexOf(open);
    if (idx == 0) {
      // splice xmlns onto the open tag right after the local name
      final tagEnd = _findTagEnd(out, open.length);
      if (tagEnd > 0) {
        final attrsPart = out.substring(open.length, tagEnd);
        final hasNs = attrsPart.contains('xmlns:stream=') ||
            attrsPart.contains(' xmlns="$_nsStreams"');
        final inject = hasNs ? '' : ' xmlns="$_nsStreams"';
        out =
            '<$local$inject$attrsPart${out.substring(tagEnd)}';
      }
    }
    out = out.replaceAll(close, '</$local>');
    return out;
  }

  static int _findTagEnd(String s, int from) {
    int quote = 0;
    for (var i = from; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (quote != 0) {
        if (c == quote) quote = 0;
      } else if (c == 0x22 || c == 0x27) {
        quote = c;
      } else if (c == 0x3E) {
        // '>'; back off self-close '/'
        if (i > 0 && s.codeUnitAt(i - 1) == 0x2F) return i - 1;
        return i;
      }
    }
    return -1;
  }

  static Element? _parseOneElement(String frame) {
    Element? out;
    final p = Parser();
    p.onStart = (Element root) {
      out ??= root;
    };
    p.onElement = (Element el) {
      out ??= el;
    };
    p.write(frame);
    return out;
  }

  static Map<String, String> _parseOpenTagAttrs(String openTag) {
    // Parse just the attributes of an unclosed open tag like
    // `<stream:stream xmlns=... ...>`. Use the streaming parser; onStart
    // gives us the element with attrs.
    Element? root;
    final p = Parser();
    p.onStart = (Element r) {
      root = r;
    };
    p.write(openTag);
    return root?.attrs ?? const <String, String>{};
  }

  // -- lifecycle ----------------------------------------------------------

  @override
  Future<void> endOutput() async {
    try {
      await _ws.close(WebSocketStatus.normalClosure);
    } catch (_) {}
  }

  @override
  Future<void> close() async {
    try {
      await _ws.close(WebSocketStatus.goingAway);
    } catch (_) {}
    if (!_done.isCompleted) _done.complete();
    if (!_incoming.isClosed) await _incoming.close();
    try {
      await _wsSub.cancel();
    } catch (_) {}
  }
}
