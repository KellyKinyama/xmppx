import 'escape.dart';

/// In-memory XML element, modelled on `ltx`'s `Element`.
///
/// Children may be `Element` (subtree) or `String` (text). Attribute values are
/// stored as plain strings; namespaces live in `xmlns` / `xmlns:prefix` attrs
/// just as in xmpp.js — there is no separate namespace map.
class Element {
  Element(this.name, [Map<String, String>? attrs])
    : attrs = attrs == null ? <String, String>{} : Map.of(attrs);

  String name;
  Map<String, String> attrs;
  final List<Object> children = <Object>[];
  Element? parent;

  /// Element name without its `prefix:` (if any).
  String get localName {
    final i = name.indexOf(':');
    return i < 0 ? name : name.substring(i + 1);
  }

  /// `prefix:` of [name], or `null` for unprefixed elements.
  String? get prefix {
    final i = name.indexOf(':');
    return i < 0 ? null : name.substring(0, i);
  }

  /// Resolve the namespace URI for this element.
  ///
  /// Prefixed elements (`stream:error`) look up `xmlns:<prefix>` walking up
  /// the tree; unprefixed elements use the default `xmlns`.
  String? getNS() {
    final p = prefix;
    if (p != null) {
      Element? cur = this;
      while (cur != null) {
        final v = cur.attrs['xmlns:$p'];
        if (v != null) return v;
        cur = cur.parent;
      }
      return null;
    }
    final own = attrs['xmlns'];
    if (own != null) return own;
    return parent?.getNS();
  }

  /// True iff this element has the given local name and (optionally) the
  /// given namespace URI. Matches ltx semantics, so prefixed names like
  /// `stream:error` test equal to `'error'`.
  bool isA(String elementName, [String? ns]) {
    if (localName != elementName) return false;
    if (ns == null) return true;
    return getNS() == ns;
  }

  /// Append a child element or text node.
  Element appendChild(Object child) {
    if (child is Element) {
      child.parent = this;
    }
    children.add(child);
    return this;
  }

  /// Create + append a child element. Returns the new child.
  Element c(String childName, [Map<String, String>? a]) {
    final child = Element(childName, a);
    appendChild(child);
    return child;
  }

  /// Append text. Returns this for chaining.
  Element t(String text) {
    children.add(text);
    return this;
  }

  Iterable<Element> get childElements => children.whereType<Element>();

  Element? getChild(String childName, [String? ns]) {
    for (final c in childElements) {
      if (c.isA(childName, ns)) return c;
    }
    return null;
  }

  List<Element> getChildren(String childName, [String? ns]) {
    final out = <Element>[];
    for (final c in childElements) {
      if (c.isA(childName, ns)) out.add(c);
    }
    return out;
  }

  String? getChildText(String childName, [String? ns]) =>
      getChild(childName, ns)?.text;

  /// Concatenated text content of direct text children.
  String get text {
    final b = StringBuffer();
    for (final c in children) {
      if (c is String) b.write(c);
    }
    return b.toString();
  }

  /// Remove this element from its parent.
  void remove() {
    final p = parent;
    if (p == null) return;
    p.children.remove(this);
    parent = null;
  }

  @override
  String toString() {
    final b = StringBuffer();
    _write(b);
    return b.toString();
  }

  void _write(StringBuffer b) {
    b
      ..write('<')
      ..write(name);
    attrs.forEach((k, v) {
      b
        ..write(' ')
        ..write(k)
        ..write('="')
        ..write(escapeAttr(v))
        ..write('"');
    });
    if (children.isEmpty) {
      b.write('/>');
      return;
    }
    b.write('>');
    for (final c in children) {
      if (c is Element) {
        c._write(b);
      } else if (c is String) {
        b.write(escapeXml(c));
      }
    }
    b
      ..write('</')
      ..write(name)
      ..write('>');
  }

  /// Serialise just the open tag (used to send the stream header before any
  /// children have been added).
  String openTag() {
    final b = StringBuffer()
      ..write('<')
      ..write(name);
    attrs.forEach((k, v) {
      b
        ..write(' ')
        ..write(k)
        ..write('="')
        ..write(escapeAttr(v))
        ..write('"');
    });
    b.write('>');
    return b.toString();
  }

  String closeTag() => '</$name>';
}
