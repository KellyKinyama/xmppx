import 'dart:async';
import 'dart:io' show X509Certificate;

import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_connection_tcp/xmppx_connection_tcp.dart';
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_resource_binding/xmppx_resource_binding.dart';
import 'package:xmppx_sasl/xmppx_sasl.dart';
import 'package:xmppx_sasl_plain/xmppx_sasl_plain.dart';
import 'package:xmppx_sasl_scram_sha1/xmppx_sasl_scram_sha1.dart';
import 'package:xmppx_session_establishment/xmppx_session_establishment.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// High-level XMPP client.
///
/// Construct with a ready [Connection] (any transport) or via [Client.tcp]
/// to dial localhost / a given host:port. Call [start] with credentials to
/// run SASL + resource binding and reach `ConnState.online`.
class Client implements SaslEntity {
  Client({required Connection connection, String? resource})
    : _connection = connection,
      _resource = resource {
    _middleware = Middleware(
      send: connection.send,
      onError: (e, _) => events.emit('error', e),
    );
    streamFeatures = StreamFeatures(middleware: _middleware);
    iqCaller = IqCaller(
      middleware: _middleware,
      send: _middleware.handleOutgoing,
    );
    iqCallee = IqCallee(middleware: _middleware);
    registerScramSha256(saslFactory);
    registerScramSha1(saslFactory);
    registerPlain(saslFactory);

    // Pipe parsed stanzas/nonzas through middleware so SASL & feature
    // handlers see them.
    connection.events.on('element', (Object? e, [Object? _]) {
      if (e is Element) _middleware.handleIncoming(e);
    });
  }

  /// Convenience factory: dial `host:port` over TCP and wrap in a Client.
  static Future<Client> tcp({
    required String host,
    int port = 5222,
    String? resource,
  }) async {
    final transport = await TcpTransport.connect(host, port);
    final conn = Connection(transport: transport);
    return Client(connection: conn, resource: resource);
  }

  /// Connect over TCP and run [start], transparently following
  /// `<see-other-host/>` stream-error redirects (RFC 6120 §4.9.3.16).
  ///
  /// Each redirect tears down the failed transport and dials the host:port
  /// carried in the error's condition element. Caps the total number of
  /// redirects at [maxRedirects] (default 3) to bound malicious or
  /// misconfigured chains. Any non-redirect [StreamError] — and the
  /// `see-other-host` itself once the cap is exceeded — is rethrown.
  static Future<Client> connectTcp({
    required String host,
    int port = 5222,
    required JID jid,
    required String password,
    String? resource,
    bool startTls = false,
    bool Function(X509Certificate)? onBadCertificate,
    int maxRedirects = 3,
  }) async {
    var targetHost = host;
    var targetPort = port;
    for (var attempt = 0; attempt <= maxRedirects; attempt++) {
      final c = await Client.tcp(
        host: targetHost,
        port: targetPort,
        resource: resource,
      );
      try {
        await c.start(
          jid: jid,
          password: password,
          startTls: startTls,
          onBadCertificate: onBadCertificate,
        );
        return c;
      } on StreamError catch (e) {
        await c.stop(timeout: const Duration(milliseconds: 500));
        final redirect = e.seeOtherHost;
        if (redirect == null || attempt == maxRedirects) rethrow;
        targetHost = redirect.host;
        targetPort = redirect.port;
      } catch (_) {
        await c.stop(timeout: const Duration(milliseconds: 500));
        rethrow;
      }
    }
    throw StateError('connectTcp: redirect loop exhausted');
  }

  final Connection _connection;
  String? _resource;

  /// User-facing event bus. **Same instance** as [Connection.events] so
  /// SASL — which listens on `entity.events` for `'nonza'` — sees raw
  /// nonzas without any forwarding indirection. Also carries the
  /// higher-level lifecycle events: `online`, `offline`.
  @override
  Emitter get events => _connection.events;

  late final Middleware _middleware;
  late final StreamFeatures streamFeatures;
  late final IqCaller iqCaller;
  late final IqCallee iqCallee;
  final SaslFactory saslFactory = SaslFactory();

  Connection get connection => _connection;
  Middleware get middleware => _middleware;

  @override
  String get domain => _connection.domain ?? '';

  @override
  Future<void> send(Element stanza) => _connection.send(stanza);

  @override
  Future<void> restart() async {
    await _connection.restart();
  }

  /// Run a full client startup: open the stream against [service] for
  /// [jid].domain, authenticate with PLAIN using [password], then bind a
  /// resource. Resolves once the client is `online`; the assigned full JID
  /// is on [Client.jid].
  ///
  /// If [startTls] is true and the server offers `<starttls/>`, the client
  /// will upgrade the underlying TCP socket to TLS before SASL. Use
  /// [onBadCertificate] to accept self-signed certs in tests.
  Future<JID> start({
    required JID jid,
    required String password,
    String? service,
    bool startTls = false,
    bool Function(X509Certificate)? onBadCertificate,
    bool enableStreamManagement = false,
  }) async {
    final completer = Completer<JID>();

    void rejectIfPending(Object err) {
      if (!completer.isCompleted) completer.completeError(err);
    }

    // Surface any middleware / SASL / parser error as a start() rejection
    // so failed auth doesn't just hang forever.
    void errListener(Object? e, [Object? _]) {
      if (e != null) rejectIfPending(e);
    }

    events.on('error', errListener);

    if (startTls) {
      _installStartTls(jid.domain, onBadCertificate);
    }

    installSasl(
      streamFeatures: streamFeatures,
      saslFactory: saslFactory,
      entity: this,
      onAuthenticate: (done, mechs, _) async {
        // Pick the first mechanism registered on the factory that the
        // server advertised. Registration order is preference order —
        // the Client ctor pre-registers SCRAM-SHA-256 > SCRAM-SHA-1 >
        // PLAIN; callers may add more (e.g. ANONYMOUS) before start().
        String? pick;
        for (final name in saslFactory.names) {
          if (mechs.contains(name)) {
            pick = name;
            break;
          }
        }
        if (pick == null) {
          throw SaslError(
            'SASL: no supported mechanism offered. '
            'Offered: ${mechs.join(', ')}',
          );
        }
        await done(
          SaslCredentials(username: jid.local, password: password),
          pick,
        );
      },
    );

    installResourceBinding(
      streamFeatures: streamFeatures,
      iqCaller: iqCaller,
      resource: _resource == null ? null : () => _resource,
      onBound: (boundJid) {
        _connection.markOnline(boundJid);
        if (enableStreamManagement) _installStreamManagement();
        if (!completer.isCompleted) completer.complete(boundJid);
        events.emit('online', boundJid);
      },
    );

    installSessionEstablishment(
      streamFeatures: streamFeatures,
      iqCaller: iqCaller,
    );

    await _connection.open(domain: jid.domain);
    return completer.future;
  }

  /// Send a stanza (alias for `send` so user-code reads naturally).
  Future<void> sendStanza(Element stanza) => _connection.send(stanza);

  /// Graceful disconnect.
  Future<void> stop({Duration? timeout}) async {
    await _connection.disconnect(timeout: timeout);
    events.emit('offline', null);
  }

  /// Register a stream-features handler that performs the STARTTLS
  /// upgrade when the server offers it.
  void _installStartTls(
    String host,
    bool Function(X509Certificate)? onBadCertificate,
  ) {
    const nsTls = 'urn:ietf:params:xml:ns:xmpp-tls';
    streamFeatures.use('starttls', nsTls, (ctx, next, feature) async {
      final proceed = Completer<void>();
      void onNonza(Object? raw, [Object? _]) {
        if (raw is Element &&
            raw.localName == 'proceed' &&
            raw.getNS() == nsTls &&
            !proceed.isCompleted) {
          proceed.complete();
        } else if (raw is Element &&
            raw.localName == 'failure' &&
            raw.getNS() == nsTls &&
            !proceed.isCompleted) {
          proceed.completeError(StateError('STARTTLS failed'));
        }
      }

      events.on('nonza', onNonza);
      try {
        await _connection.send(Element('starttls', {'xmlns': nsTls}));
        await proceed.future.timeout(const Duration(seconds: 10));
      } finally {
        events.off('nonza', onNonza);
      }
      final t = _connection.transport;
      if (t is TcpTransport) {
        await t.upgradeClient(host: host, onBadCertificate: onBadCertificate);
      }
      await _connection.restart();
      return null;
    });
  }

  // ----- XEP-0198 client-side auto-handler (C28) -----
  // Opt-in via `Client.start(enableStreamManagement: true)`. Sends
  // `<enable/>` after bind; counts inbound iq/message/presence; replies
  // `<a h=N/>` to server `<r/>`. Does NOT implement resumption or
  // outbound queue/replay yet (that is a follow-up batch). Without this,
  // the server-side C27 scheduler will tear the connection down for
  // any client that opted into SM but doesn't ack.
  static const String _nsSm3 = 'urn:xmpp:sm:3';
  bool _smEnabled = false;
  int _smInbound = 0;
  /// Whether stream-management has been confirmed by the server
  /// (`<enabled/>` received). Read-only.
  bool get smEnabled => _smEnabled;
  /// Count of inbound stanzas (iq/message/presence) received since
  /// `<enabled/>`. Mirrors what we report in `<a h=N/>`.
  int get smInbound => _smInbound;

  void _installStreamManagement() {
    void onElement(Object? raw, [Object? __]) {
      if (raw is! Element) return;
      final ns = raw.getNS();
      if (ns == _nsSm3) {
        switch (raw.localName) {
          case 'enabled':
            _smEnabled = true;
            _smInbound = 0;
            return;
          case 'r':
            // Reply with current inbound count. Fire-and-forget; the
            // connection may already be tearing down.
            unawaited(_connection.send(
                Element('a', {'xmlns': _nsSm3, 'h': '$_smInbound'})));
            return;
          case 'a':
          case 'failed':
            return; // no replay/resume yet
        }
      }
      // Count true stanzas only.
      if (raw.name == 'iq' || raw.name == 'message' || raw.name == 'presence') {
        _smInbound = (_smInbound + 1) & 0xFFFFFFFF;
      }
    }

    _connection.events.on('element', onElement);
    // Send <enable/> after bind. resume='false' until we implement queue
    // replay; the server respects the attr per XEP-0198 §3.
    unawaited(_connection.send(
        Element('enable', {'xmlns': _nsSm3, 'resume': 'false'})));
  }
}
