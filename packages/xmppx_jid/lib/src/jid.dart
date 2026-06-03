import 'escape.dart' as esc;

/// XMPP address. Immutable-by-convention; setters return `this`.
class JID {
  JID(String? local, String domain, [String? resource]) {
    if (domain.isEmpty) {
      throw ArgumentError('JID requires a non-empty domain');
    }
    setDomain(domain);
    setLocal(local ?? '');
    setResource(resource ?? '');
  }

  String _local = '';
  String _domain = '';
  String _resource = '';

  String get local => _local;
  String get domain => _domain;
  String get resource => _resource;

  set local(String v) {
    setLocal(v);
  }

  set domain(String v) {
    setDomain(v);
  }

  set resource(String v) {
    setResource(v);
  }

  JID setLocal(String local, {bool? escape}) {
    var l = local;
    final doEscape = escape ?? esc.detect(l);
    if (doEscape) l = esc.escape(l);
    _local = l.toLowerCase();
    return this;
  }

  String getLocal({bool unescape = false}) =>
      unescape ? esc.unescape(_local) : _local;

  JID setDomain(String domain) {
    _domain = domain.toLowerCase();
    return this;
  }

  String getDomain() => _domain;

  JID setResource(String resource) {
    _resource = resource;
    return this;
  }

  String getResource() => _resource;

  /// Bare JID (no resource). Returns this if already bare.
  JID bare() {
    if (_resource.isEmpty) return this;
    return JID(_local, _domain);
  }

  bool equals(JID other) =>
      _local == other._local &&
      _domain == other._domain &&
      _resource == other._resource;

  @override
  bool operator ==(Object other) => other is JID && equals(other);

  @override
  int get hashCode => Object.hash(_local, _domain, _resource);

  @override
  String toString({bool unescape = false}) {
    var s = _domain;
    if (_local.isNotEmpty) {
      s = '${getLocal(unescape: unescape)}@$s';
    }
    if (_resource.isNotEmpty) {
      s = '$s/$_resource';
    }
    return s;
  }
}
