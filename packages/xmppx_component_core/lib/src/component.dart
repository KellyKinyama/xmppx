import 'dart:async';
import 'dart:convert' show utf8;

import 'package:crypto/crypto.dart' show sha1;
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_connection_tcp/xmppx_connection_tcp.dart';
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// XEP-0114 namespace for external components ("accept" variant — the
/// component connects out to the server, server accepts it).
const String componentNamespace = 'jabber:component:accept';

/// Stream namespace tweak for components: per XEP-0114 the opening header
/// does NOT carry `version='1.0'` (the protocol predates XMPP 1.0
/// features). The default [Connection.headerElement] adds it; this
/// subclass strips it back out.
class ComponentConnection extends Connection {
  ComponentConnection({required super.transport})
    : super(namespace: componentNamespace);

  @override
  Element headerElement({required String domain, String? lang}) {
    final el = super.headerElement(domain: domain, lang: lang);
    el.attrs.remove('version');
    return el;
  }
}

/// XEP-0114 external-component client.
///
/// Typical use:
/// ```dart
/// final c = await Component.tcp(host: 'localhost', port: 5347,
///                               domain: 'muc.example.com');
/// await c.connect(secret: 'shared-secret');
/// // c is now authenticated; send/receive stanzas via c.send / c.events.
/// ```
///
/// The component MUST stamp `from` on every outgoing stanza per XEP-0114
/// §4 — [send] does this automatically using [domain] when the caller
/// omits it.
class Component {
  Component(this._connection, {required this.domain});

  final Connection _connection;
  final String domain;

  Connection get connection => _connection;
  Emitter get events => _connection.events;

  /// Convenience: dial `host:port` (default component port 5347) and
  /// wrap in a [Component]. Does NOT open the stream — call [connect].
  static Future<Component> tcp({
    required String host,
    int port = 5347,
    required String domain,
  }) async {
    final transport = await TcpTransport.connect(host, port);
    final conn = ComponentConnection(transport: transport);
    return Component(conn, domain: domain);
  }

  /// Open the stream, run the SHA-1 handshake (XEP-0114 §4), and
  /// resolve once the server replies `<handshake/>`. Throws if the
  /// server returns anything else or the stream errors out first.
  Future<void> connect({required String secret}) async {
    final root = await _connection.open(domain: domain);
    final id = root.attrs['id'];
    if (id == null || id.isEmpty) {
      throw StateError(
        'component handshake: server <stream:stream> has no id',
      );
    }
    final digest = sha1.convert(utf8.encode('$id$secret')).toString();
    final reply = await _sendReceive(Element('handshake')..t(digest));
    if (reply.name != 'handshake') {
      throw StateError(
        'component handshake: unexpected reply <${reply.name}/>',
      );
    }
  }

  /// Send a stanza. Per XEP-0114 every outgoing stanza must carry a
  /// `from` attribute; if the caller omitted it we stamp [domain].
  Future<void> send(Element stanza) {
    if (_isStanza(stanza) && (stanza.attrs['from'] ?? '').isEmpty) {
      stanza.attrs['from'] = domain;
    }
    return _connection.send(stanza);
  }

  /// Graceful close — delegates to the underlying [Connection].
  Future<void> disconnect({Duration? timeout}) =>
      _connection.disconnect(timeout: timeout);

  Future<Element> _sendReceive(Element out) {
    final completer = Completer<Element>();
    void onElement(Object? raw, [Object? _]) {
      if (raw is! Element) return;
      if (completer.isCompleted) return;
      completer.complete(raw);
    }

    void onError(Object? err, [Object? _]) {
      if (completer.isCompleted) return;
      completer.completeError(err ?? StateError('component stream error'));
    }

    _connection.events.on('element', onElement);
    _connection.events.on('error', onError);
    unawaited(_connection.send(out));
    return completer.future.whenComplete(() {
      _connection.events.off('element', onElement);
      _connection.events.off('error', onError);
    });
  }

  static bool _isStanza(Element el) =>
      el.name == 'iq' || el.name == 'message' || el.name == 'presence';
}
