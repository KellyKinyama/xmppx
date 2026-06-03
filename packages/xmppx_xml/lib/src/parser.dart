import 'element.dart';
import 'escape.dart';
import 'xml_error.dart';

/// Streaming XML parser tailored for XMPP streams.
///
/// The XMPP wire is a never-ending root element (`<stream:stream>`) whose
/// direct children are stanzas. This parser emits:
///
/// - [onStart]   when the root open-tag is seen
/// - [onElement] when each top-level child closes
/// - [onEnd]     when the root closes
/// - [onError]   on any malformed input (the parser then refuses further data)
///
/// `xmlns` handling is left to the consumer; attributes are stored verbatim,
/// matching `ltx` semantics.
class Parser {
  Parser();

  void Function(Element root)? onStart;
  void Function(Element child)? onElement;
  void Function()? onEnd;
  void Function(XmlError err)? onError;

  Element? _root;
  Element? _cursor;
  final StringBuffer _buf = StringBuffer();
  bool _ended = false;
  bool _broken = false;

  /// Feed a chunk of XML text. Safe across element boundaries; unfinished
  /// tokens are buffered until the next call.
  void write(String chunk) {
    if (_broken || _ended) return;
    _buf.write(chunk);
    _drain();
  }

  /// Signal end-of-stream from the transport (socket closed).
  void end() {
    if (_broken) return;
    if (!_ended) {
      // Treat truncated input as silent close unless we were mid-token; for
      // simplicity we just stop here.
      _ended = true;
    }
  }

  void _fail(String msg) {
    _broken = true;
    final cb = onError;
    if (cb != null) cb(XmlError(msg));
  }

  void _drain() {
    var s = _buf.toString();
    var i = 0;
    while (i < s.length && !_broken && !_ended) {
      final lt = s.indexOf('<', i);
      if (lt < 0) {
        // pure text up to end of buffer; flush to cursor and stop
        if (_cursor != null && _cursor != _root) {
          final txt = _decodeEntities(s.substring(i));
          _cursor!.t(txt);
        }
        i = s.length;
        break;
      }
      if (lt > i) {
        if (_cursor != null && _cursor != _root) {
          _cursor!.t(_decodeEntities(s.substring(i, lt)));
        }
        // text before root or between top-level children: ignore (whitespace)
      }
      // need to find tag end
      final next = lt + 1 < s.length ? s.codeUnitAt(lt + 1) : -1;
      int tagEnd;
      if (next == 0x21) {
        // <! ... could be <!-- comment --> or <![CDATA[...]]>
        if (s.startsWith('<!--', lt)) {
          final end = s.indexOf('-->', lt + 4);
          if (end < 0) break; // incomplete
          tagEnd = end + 2;
          i = tagEnd + 1;
          continue;
        }
        if (s.startsWith('<![CDATA[', lt)) {
          final end = s.indexOf(']]>', lt + 9);
          if (end < 0) break;
          if (_cursor != null && _cursor != _root) {
            _cursor!.t(s.substring(lt + 9, end));
          }
          i = end + 3;
          continue;
        }
        // unknown <!..> declaration; skip to next '>'
        final end = s.indexOf('>', lt + 2);
        if (end < 0) break;
        i = end + 1;
        continue;
      }
      if (next == 0x3F) {
        // <?xml ...?> processing instruction; skip
        final end = s.indexOf('?>', lt + 2);
        if (end < 0) break;
        i = end + 2;
        continue;
      }
      tagEnd = _findTagEnd(s, lt + 1);
      if (tagEnd < 0) break; // incomplete tag; wait for more data
      final raw = s.substring(lt + 1, tagEnd);
      if (raw.isEmpty) {
        _fail('Empty tag');
        break;
      }
      if (raw.codeUnitAt(0) == 0x2F) {
        // closing tag </name>
        _handleClose(raw.substring(1).trim());
      } else if (raw.codeUnitAt(raw.length - 1) == 0x2F) {
        // self-closing <name .../>
        _handleOpen(raw.substring(0, raw.length - 1), selfClosing: true);
      } else {
        _handleOpen(raw, selfClosing: false);
      }
      i = tagEnd + 1;
    }
    // keep anything we did not consume
    if (i >= s.length) {
      _buf.clear();
    } else {
      final rest = s.substring(i);
      _buf
        ..clear()
        ..write(rest);
    }
  }

  /// Find the index of the matching '>' for a tag that started just after
  /// `from`. Returns -1 if the tag is incomplete in the buffer.
  ///
  /// Quotes (`"` or `'`) inside attribute values must not terminate the tag.
  int _findTagEnd(String s, int from) {
    var i = from;
    int quote = 0;
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (quote != 0) {
        if (c == quote) quote = 0;
      } else {
        if (c == 0x22 || c == 0x27) {
          quote = c;
        } else if (c == 0x3E) {
          return i;
        }
      }
      i++;
    }
    return -1;
  }

  void _handleOpen(String body, {required bool selfClosing}) {
    final attrs = <String, String>{};
    final name = _parseNameAndAttrs(body, attrs);
    if (name == null) return; // _fail already invoked

    final el = Element(name, attrs);

    if (_root == null) {
      _root = el;
      _cursor = el;
      final cb = onStart;
      if (cb != null) cb(el);
      if (selfClosing) {
        // <stream/> would also close immediately
        _ended = true;
        final ec = onEnd;
        if (ec != null) ec();
      }
      return;
    }

    final parent = _cursor!;
    if (identical(parent, _root)) {
      // Top-level stanza: parent it to the root so namespace inheritance
      // works, but do NOT add to root.children (a long-lived `<stream:stream>`
      // would otherwise grow unboundedly).
      el.parent = parent;
    } else {
      parent.appendChild(el);
    }
    if (selfClosing) {
      if (identical(parent, _root)) {
        _emitChild(el);
      }
    } else {
      _cursor = el;
    }
  }

  void _handleClose(String name) {
    final cur = _cursor;
    if (cur == null) {
      _fail('Close tag </$name> with no open element');
      return;
    }
    if (cur.name != name) {
      _fail('Mismatched close tag: expected </${cur.name}>, got </$name>');
      return;
    }
    if (identical(cur, _root)) {
      _ended = true;
      final cb = onEnd;
      if (cb != null) cb();
      _cursor = null;
      return;
    }
    final parent = cur.parent;
    if (parent == null) {
      _fail('Detached cursor during close');
      return;
    }
    _cursor = parent;
    if (identical(parent, _root)) {
      _emitChild(cur);
    }
  }

  void _emitChild(Element el) {
    final cb = onElement;
    if (cb != null) cb(el);
  }

  /// Parse `name k="v" k='v' k=v` into [out]; returns the element name or
  /// null on failure (in which case [_fail] was called).
  String? _parseNameAndAttrs(String body, Map<String, String> out) {
    var i = 0;
    while (i < body.length && !_isSpace(body.codeUnitAt(i))) {
      i++;
    }
    final name = body.substring(0, i);
    if (name.isEmpty) {
      _fail('Tag with empty name');
      return null;
    }
    while (i < body.length) {
      while (i < body.length && _isSpace(body.codeUnitAt(i))) {
        i++;
      }
      if (i >= body.length) break;
      final keyStart = i;
      while (i < body.length &&
          body.codeUnitAt(i) != 0x3D &&
          !_isSpace(body.codeUnitAt(i))) {
        i++;
      }
      final key = body.substring(keyStart, i);
      if (key.isEmpty) {
        _fail('Attribute with empty name in <$name>');
        return null;
      }
      while (i < body.length && _isSpace(body.codeUnitAt(i))) {
        i++;
      }
      if (i >= body.length || body.codeUnitAt(i) != 0x3D) {
        // valueless attribute — store empty string
        out[key] = '';
        continue;
      }
      i++; // consume '='
      while (i < body.length && _isSpace(body.codeUnitAt(i))) {
        i++;
      }
      if (i >= body.length) {
        _fail('Truncated attribute $key in <$name>');
        return null;
      }
      final q = body.codeUnitAt(i);
      String value;
      if (q == 0x22 || q == 0x27) {
        final endQ = body.indexOf(String.fromCharCode(q), i + 1);
        if (endQ < 0) {
          _fail('Unterminated attribute $key in <$name>');
          return null;
        }
        value = body.substring(i + 1, endQ);
        i = endQ + 1;
      } else {
        final start = i;
        while (i < body.length && !_isSpace(body.codeUnitAt(i))) {
          i++;
        }
        value = body.substring(start, i);
      }
      out[key] = _decodeEntities(value);
    }
    return name;
  }

  static bool _isSpace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  String _decodeEntities(String s) {
    if (!s.contains('&')) return s;
    final out = StringBuffer();
    var i = 0;
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (c != 0x26) {
        out.writeCharCode(c);
        i++;
        continue;
      }
      final semi = s.indexOf(';', i + 1);
      if (semi < 0) {
        // dangling '&' — keep as-is and stop scanning entities
        out.write(s.substring(i));
        break;
      }
      final body = s.substring(i + 1, semi);
      final resolved = resolveEntity(body);
      if (resolved == null) {
        // unknown entity: keep raw text rather than failing — matches ltx
        out.write(s.substring(i, semi + 1));
      } else {
        out.write(resolved);
      }
      i = semi + 1;
    }
    return out.toString();
  }
}
