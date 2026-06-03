import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

const _nsSasl = 'urn:ietf:params:xml:ns:xmpp-sasl';
const _nsSasl2 = 'urn:xmpp:sasl:2';
const _nsComponent = 'jabber:component:accept';
const _nsFast = 'urn:xmpp:fast:0';

const List<List<String>> _sensitives = [
  ['handshake', _nsComponent],
  ['auth', _nsSasl],
  ['challenge', _nsSasl],
  ['response', _nsSasl],
  ['success', _nsSasl],
  ['challenge', _nsSasl2],
  ['response', _nsSasl2],
];

/// Deep copy of [e] — children + attrs are independent, parent links
/// re-established on the cloned subtree.
Element cloneElement(Element e) {
  final out = Element(e.name, Map.of(e.attrs));
  for (final c in e.children) {
    if (c is Element) {
      out.appendChild(cloneElement(c));
    } else if (c is String) {
      out.t(c);
    }
  }
  return out;
}

bool _isSensitive(Element e) {
  if (e.children.isEmpty) return false;
  for (final s in _sensitives) {
    if (e.isA(s[0], s[1])) return true;
  }
  return false;
}

void _hide(Element? e) {
  if (e == null) return;
  e.children.clear();
  e.appendChild(Element('hidden', {'xmlns': 'xmppx'}));
}

/// Return a redacted copy of [e]: SASL/SASL2/component payloads are
/// replaced with `<hidden xmlns="xmppx"/>`. The original element is not
/// mutated. Non-sensitive elements are returned unchanged.
Element hideSensitive(Element e) {
  if (_isSensitive(e)) {
    final c = cloneElement(e);
    _hide(c);
    return c;
  }
  if (e.isA('authenticate', _nsSasl2)) {
    final c = cloneElement(e);
    _hide(c.getChild('initial-response'));
    return c;
  }
  if (e.getNS() == _nsSasl2) {
    final c = cloneElement(e);
    _hide(c.getChild('additional-data'));
    final token = c.getChild('token', _nsFast);
    if (token != null) token.attrs['token'] = 'hidden by xmppx';
    return c;
  }
  return e;
}

/// Subscribe to incoming/outgoing wire events on [events] and print each
/// to [log] (defaults to [print]). No-op unless [force] is true or the
/// `XMPPX_DEBUG` environment variable is non-empty.
///
/// Returns a teardown that detaches all listeners. Listens on the same
/// event names as `@xmpp/debug`: `element` (IN), `send` (OUT), `error`,
/// `status`.
void Function() installDebug(
  Emitter events, {
  bool force = false,
  void Function(String line)? log,
}) {
  final envOn = (const String.fromEnvironment('XMPPX_DEBUG')).isNotEmpty;
  if (!force && !envOn) return () {};
  final out = log ?? print;

  void inListener(Object? data, [Object? _]) {
    if (data is Element) out('IN\n${hideSensitive(data)}');
  }

  void sendListener(Object? data, [Object? _]) {
    if (data is Element) out('OUT\n${hideSensitive(data)}');
  }

  void errListener(Object? err, [Object? _]) {
    if (err != null) out('ERROR $err');
  }

  void statusListener(Object? s, [Object? value]) {
    out('status $s ${value ?? ''}');
  }

  events.on('element', inListener);
  events.on('send', sendListener);
  events.on('error', errListener);
  events.on('status', statusListener);

  return () {
    events.off('element', inListener);
    events.off('send', sendListener);
    events.off('error', errListener);
    events.off('status', statusListener);
  };
}
