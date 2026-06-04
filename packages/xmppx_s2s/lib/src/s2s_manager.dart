import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'dialback_key.dart';
import 'srv_resolver.dart';

const String _nsServer = 'jabber:server';
const String _nsStreams = 'http://etherx.jabber.org/streams';
const String _nsDb = 'jabber:server:dialback';
const String _nsStanzas = 'urn:ietf:params:xml:ns:xmpp-stanzas';
const String _nsSasl = 'urn:ietf:params:xml:ns:xmpp-sasl';
const String _nsTls = 'urn:ietf:params:xml:ns:xmpp-tls';
const String _nsBidi = 'urn:xmpp:bidi';
const String _nsBidiFeature = 'urn:xmpp:features:bidi';

/// Extract CN from an OpenSSL-formatted X.509 subject string
/// (e.g. `CN=a.example,O=Acme`). Returns null if absent.
String? _subjectCN(String subject) {
  final m = RegExp(r'CN=([^,/]+)').firstMatch(subject);
  return m?.group(1)?.trim();
}

/// Abstract bidirectional byte channel for an inbound s2s peer.
/// Wraps either a `Socket`/`SecureSocket` (the historical c2s/s2s
/// path) or any transport that bundles its own TLS/QUIC handshake
/// (e.g. QUIC via xmppx_quic — see [S2SManager.acceptChannel]).
abstract class S2sChannel {
  /// Push bytes to the peer.
  void add(List<int> data);

  /// Wait until prior writes have been flushed (or no-op for
  /// transports that flush implicitly per call).
  Future<void> flush();

  /// Close the channel (typically after writing `</stream:stream>`).
  Future<void> close();

  /// Subscribe to inbound bytes.
  StreamSubscription<List<int>> listen(
    void Function(List<int> data) onData, {
    void Function()? onDone,
    void Function(Object error)? onError,
  });

  /// Whether the underlying transport is already encrypted (TLS or
  /// QUIC). Used to decide if STARTTLS should be offered (no) and
  /// whether SASL EXTERNAL is permissible.
  bool get isEncrypted;

  /// Peer's X.509 certificate when [isEncrypted] AND the transport
  /// surfaces a TLS client cert (i.e. `SecureSocket`). `null` for
  /// QUIC and for plain `Socket`.
  X509Certificate? get peerCertificate;

  /// True iff this channel supports a STARTTLS upgrade in place.
  /// False for any transport that handles encryption itself (QUIC).
  bool get canStartTls;

  /// Run STARTTLS, returning a new channel that wraps the now-encrypted
  /// connection. Throws [UnsupportedError] when [canStartTls] is false.
  Future<S2sChannel> startTls(SecurityContext context);
}

class _SocketChannel implements S2sChannel {
  _SocketChannel(this._socket);
  Socket _socket;

  @override
  void add(List<int> data) => _socket.add(data);

  @override
  Future<void> flush() => _socket.flush();

  @override
  Future<void> close() async {
    await _socket.close();
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> data) onData, {
    void Function()? onDone,
    void Function(Object error)? onError,
  }) =>
      _socket.listen(
        onData,
        onDone: onDone,
        onError: onError == null ? null : (Object e, StackTrace _) => onError(e),
        cancelOnError: false,
      );

  @override
  bool get isEncrypted => _socket is SecureSocket;

  @override
  X509Certificate? get peerCertificate {
    final s = _socket;
    return s is SecureSocket ? s.peerCertificate : null;
  }

  @override
  bool get canStartTls => _socket is! SecureSocket;

  @override
  Future<S2sChannel> startTls(SecurityContext context) async {
    final secure = await SecureSocket.secureServer(_socket, context);
    _socket = secure;
    return this;
  }
}

/// A peer the local server knows how to dial out to. In real deployments
/// the host/port come from DNS SRV lookups; this MVP keeps a static map.
///
/// Set [tls] to use XEP-0368 "direct TLS" for the outbound dial:
/// `SecureSocket.connect` instead of plain `Socket.connect`. [clientContext]
/// optionally supplies a [SecurityContext] (e.g. with our own cert chain
/// for SASL EXTERNAL); [onBadCertificate] accepts a self-signed peer in
/// test environments.
class S2SPeer {
  S2SPeer(
    this.domain,
    this.host,
    this.port, {
    this.tls = false,
    this.clientContext,
    this.onBadCertificate,
  });
  final String domain;
  final String host;
  final int port;
  final bool tls;
  final SecurityContext? clientContext;
  final bool Function(X509Certificate)? onBadCertificate;
}

/// XEP-0220 Server Dialback federation manager.
///
/// **Two-connection dialback** (XEP-0220 §2):
///
///   1. Originating Server (OS) opens stream to Receiving Server (RS),
///      sends `<db:result from=OS to=RS>KEY</db:result>` where
///      `KEY = HMAC-SHA-256(SHA-256(OS.secret), "RS OS RS_STREAM_ID")`.
///   2. RS opens a SEPARATE "Authoritative" (verify) connection to OS,
///      sends `<db:verify from=RS to=OS id=RS_STREAM_ID>KEY</db:verify>`.
///   3. OS recomputes the key from its own secret and replies
///      `<db:verify type='valid'/>` (or `invalid`) on the verify socket.
///   4. RS then replies `<db:result type='valid'/>` (or `invalid`) on
///      the ORIGINAL connection. OS is now authenticated for its domain.
///
/// Each [S2SManager] holds ITS OWN secret. The secret never leaves the
/// host. Peers do not need to share a secret — they share knowledge of
/// each other's [S2SPeer] host/port so the verify-out connection can be
/// dialed (real deployments use DNS SRV).
class S2SManager {
  S2SManager({
    required this.server,
    required this.secret,
    this.maxStanzaSize = 262144,
    this.maxConnections = 500,
    this.maxConnectionsPerIp = 20,
    this.maxAcceptsPerIp = 30,
    this.acceptWindow = const Duration(minutes: 1),
    SrvResolver? srvResolver,
    SecurityContext? defaultClientContext,
    bool Function(X509Certificate)? defaultOnBadCertificate,
    this.serverTlsContext,
    this.requireEncryption = false,
  })  : srvResolver = srvResolver ?? UdpSrvResolver(),
        _defaultClientContext = defaultClientContext,
        _defaultOnBadCertificate = defaultOnBadCertificate {
    server.remoteRouter = _onOutbound;
  }

  /// Optional [SecurityContext] used for STARTTLS upgrade (RFC 6120 §5)
  /// on the plain inbound s2s listener. When non-null, [_Incoming] will
  /// advertise `<starttls/>` in its stream features and upgrade the
  /// socket on `<starttls/>`. Independent of the direct-TLS `tlsContext`
  /// parameter to [listen] (XEP-0368).
  final SecurityContext? serverTlsContext;

  /// When true, the inbound side rejects dialback / EXTERNAL on an
  /// unencrypted socket with `<policy-violation/>`, and the outbound
  /// side refuses to dial peers that don't offer STARTTLS. Real
  /// production deployments should enable this; tests leave it false.
  final bool requireEncryption;

  final Server server;
  final String secret;
  /// Soft cap (chars) on a single in-flight XML element on s2s
  /// connections. Mirrors `Server.maxStanzaSize` on the c2s side
  /// (RFC 6120 §4.9.3.14). Applied to both inbound and outbound
  /// peer streams.
  final int maxStanzaSize;
  /// Hard cap on total concurrent inbound s2s peer connections.
  final int maxConnections;
  /// Hard cap on concurrent inbound s2s peer connections from a
  /// single source IP. s2s peers commonly run only one connection per
  /// direction so the default 20 is already generous.
  final int maxConnectionsPerIp;
  /// Max TCP accepts from a single peer IP within [acceptWindow]
  /// before further accepts are short-circuited (destroy +
  /// `s2s-accept-rate-limit` event). Complements [maxConnectionsPerIp]
  /// (concurrency cap, which a fast reconnect loop can flap through).
  /// Sliding-window count, same shape as the c2s accept throttle
  /// (C24). Default 30/minute is generous for a legitimate peer
  /// reconnecting after a network blip but stops accept-flood DoS.
  final int maxAcceptsPerIp;
  final Duration acceptWindow;

  final Map<String, int> _connsByIp = {};
  final Map<String, List<DateTime>> _acceptsByIp = {};
  int _conns = 0;

  /// Optional DNS SRV resolver used to auto-discover peer endpoints
  /// for domains not pre-registered via [registerPeer]. Defaults to a
  /// [UdpSrvResolver] pointed at `1.1.1.1`. Tests can inject a fake.
  final SrvResolver srvResolver;
  final SecurityContext? _defaultClientContext;
  final bool Function(X509Certificate)? _defaultOnBadCertificate;
  final Map<String, Future<({S2SPeer? peer, int ttlSeconds})>>
      _resolving = {};
  String get domain => server.domain;

  final Map<String, S2SPeer> _peers = {};
  /// Wall-clock expiry for SRV-resolved peers. Entries are absent for
  /// statically [registerPeer]-ed peers (they never expire). When
  /// `DateTime.now()` passes the stored expiry the entry is dropped
  /// from [_peers] on the next outbound attempt and re-resolved.
  final Map<String, DateTime> _peerExpiry = {};
  final Map<String, _Outgoing> _outgoing = {};
  final Set<_Incoming> _incoming = {};
  /// XEP-0288 bidi: inbound s2s connections (we are receiver, peer is
  /// initiator) for which the peer sent `<bidi xmlns='urn:xmpp:bidi'/>`
  /// after dialback authentication. We reuse them for outbound delivery
  /// to that peer instead of opening a second TCP connection. Keyed by
  /// the dialback-verified remote domain.
  final Map<String, _Incoming> _bidiInbound = {};
  ServerSocket? _listener;
  SecureServerSocket? _secureListener;

  /// Register a known peer endpoint. Required before any local user
  /// sends a stanza to a JID at that peer's domain, and before any
  /// inbound dialback from that peer can be verified (we need to know
  /// the peer's authoritative host:port to open the verify socket).
  void registerPeer(S2SPeer peer) {
    _peers[peer.domain] = peer;
    // Static registration overrides any prior SRV expiry — the caller
    // is asserting authoritative endpoint knowledge.
    _peerExpiry.remove(peer.domain);
  }

  /// Drop any cached endpoint for [remote] and tear down its outgoing
  /// connection. Next outbound stanza will re-resolve via SRV (if no
  /// static [registerPeer] entry exists). Statically registered peers
  /// can also be forgotten this way — caller can re-`registerPeer` to
  /// install fresh endpoint data.
  void forgetPeer(String remote) {
    _peers.remove(remote);
    _peerExpiry.remove(remote);
    final out = _outgoing.remove(remote);
    if (out != null) unawaited(out.close());
  }

  /// Bind the inbound s2s listener. Returns the bound port.
  ///
  /// If [tlsContext] is non-null the listener is a `SecureServerSocket`
  /// (XEP-0368 direct TLS for s2s) using [tlsContext] for the server
  /// certificate; clients connect via [SecureSocket.connect].
  /// [requestClientCertificate] / [requireClientCertificate] map to
  /// the same `SecureServerSocket.bind` flags so the peer can present a
  /// client cert for SASL EXTERNAL.
  Future<int> listen({
    String host = '0.0.0.0',
    int port = 0,
    SecurityContext? tlsContext,
    bool requestClientCertificate = false,
    bool requireClientCertificate = false,
  }) async {
    if (tlsContext != null) {
      final s = await SecureServerSocket.bind(
        host,
        port,
        tlsContext,
        requestClientCertificate: requestClientCertificate,
        requireClientCertificate: requireClientCertificate,
      );
      _secureListener = s;
      s.listen(_onAccept);
      return s.port;
    }
    final s = await ServerSocket.bind(host, port);
    _listener = s;
    s.listen(_onAccept);
    return s.port;
  }

  Future<void> close() async {
    await _listener?.close();
    _listener = null;
    await _secureListener?.close();
    _secureListener = null;
    for (final c in _outgoing.values.toList()) {
      await c.close();
    }
    _outgoing.clear();
    for (final c in _incoming.toList()) {
      await c.close();
    }
    _incoming.clear();
  }

  // -- outbound ---------------------------------------------------------

  void _onOutbound(Element stanza, JID from) {
    final to = stanza.attrs['to'];
    if (to == null || to.isEmpty) return;
    final toJid = parseJid(to);
    final remote = toJid.domain;
    var peer = _peers[remote];
    if (peer != null) {
      final expiry = _peerExpiry[remote];
      if (expiry != null && DateTime.now().isAfter(expiry)) {
        // SRV TTL elapsed — drop and re-resolve.
        forgetPeer(remote);
        peer = null;
      }
    }
    if (peer == null) {
      // Try DNS SRV before bouncing. While resolution is in flight
      // we queue the stanza on a Future so a burst of outbound
      // stanzas to the same domain only triggers one lookup.
      unawaited(_resolveAndDeliver(remote, stanza, from));
      return;
    }
    _sendVia(peer, remote, stanza);
  }

  Future<void> _resolveAndDeliver(
    String remote,
    Element stanza,
    JID from,
  ) async {
    final result =
        await _resolving.putIfAbsent(remote, () => _resolvePeer(remote));
    _resolving.remove(remote);
    final peer = result.peer;
    if (peer == null) {
      _bounceUnreachable(stanza, from);
      return;
    }
    _peers[remote] = peer;
    if (result.ttlSeconds > 0) {
      _peerExpiry[remote] = DateTime.now()
          .add(Duration(seconds: result.ttlSeconds));
    }
    _sendVia(peer, remote, stanza);
  }

  /// Look up the peer's preferred direct-TLS endpoint
  /// (`_xmpps-server._tcp.{remote}`, XEP-0368), then fall back to
  /// `_xmpp-server._tcp.{remote}` (RFC 6120 §3.2.1), then to an A/AAAA
  /// record on port 5269. Returns `(null, 0)` if none resolve. The
  /// second tuple element is the SRV record's TTL in seconds (0 for
  /// the A/AAAA fallback — no TTL tracked there).
  Future<({S2SPeer? peer, int ttlSeconds})> _resolvePeer(
      String remote) async {
    // 1. Direct TLS (XEP-0368).
    final tlsRecs =
        await srvResolver.lookup('_xmpps-server._tcp.$remote');
    for (final r in tlsRecs) {
      return (
        peer: S2SPeer(
          remote,
          r.target,
          r.port,
          tls: true,
          clientContext: _defaultClientContext,
          onBadCertificate: _defaultOnBadCertificate,
        ),
        ttlSeconds: r.ttl,
      );
    }
    // 2. STARTTLS / plain (RFC 6120).
    final plainRecs =
        await srvResolver.lookup('_xmpp-server._tcp.$remote');
    for (final r in plainRecs) {
      return (
        peer: S2SPeer(
          remote,
          r.target,
          r.port,
          tls: false,
          // Auto-resolved peers inherit the default client context so
          // they can opportunistically upgrade via STARTTLS
          // (RFC 6120 §5).
          clientContext: _defaultClientContext,
          onBadCertificate: _defaultOnBadCertificate,
        ),
        ttlSeconds: r.ttl,
      );
    }
    // 3. Fallback: A/AAAA on canonical port 5269.
    try {
      final addrs = await InternetAddress.lookup(remote);
      if (addrs.isNotEmpty) {
        return (
          peer: S2SPeer(
            remote,
            remote,
            5269,
            tls: false,
            clientContext: _defaultClientContext,
            onBadCertificate: _defaultOnBadCertificate,
          ),
          ttlSeconds: 0,
        );
      }
    } catch (_) {}
    return (peer: null, ttlSeconds: 0);
  }

  void _sendVia(S2SPeer peer, String remote, Element stanza) {
    // XEP-0288: if the remote initiated to us and sent <bidi/>, reuse
    // that inbound connection rather than dialing out.
    final bidi = _bidiInbound[remote];
    if (bidi != null) {
      bidi.writeStanza(stanza);
      return;
    }
    var out = _outgoing[remote];
    if (out == null) {
      out = _Outgoing(
        localDomain: domain,
        remoteDomain: remote,
        peer: peer,
        secret: secret,
        maxStanzaSize: maxStanzaSize,
        onStanza: server.routeRemoteInbound,
      );
      final created = out;
      _outgoing[remote] = created;
      created.done.whenComplete(() {
        if (identical(_outgoing[remote], created)) {
          _outgoing.remove(remote);
        }
        // If this connection never authenticated AND the peer came
        // from SRV (i.e. has an expiry entry), evict the cache so the
        // next outbound attempt re-resolves rather than re-dialling
        // the same dead endpoint.
        if (!created.authenticated && _peerExpiry.containsKey(remote)) {
          _peers.remove(remote);
          _peerExpiry.remove(remote);
        }
      });
      created.start();
    }
    out.send(stanza);
  }

  void _bounceUnreachable(Element stanza, JID sender) {
    if (stanza.name == 'presence') {
      server.events.emit('drop', stanza);
      return;
    }
    final to = stanza.attrs['to'] ?? '';
    final err = Element(stanza.name, {
      'type': 'error',
      'id': stanza.attrs['id'] ?? '',
      'from': to,
      'to': sender.toString(),
    });
    final e = err.c('error', {'type': 'cancel'});
    e.c('remote-server-not-found', {'xmlns': _nsStanzas});
    try {
      server.routeRemoteInbound(err, parseJid(to));
    } catch (_) {
      server.events.emit('drop', stanza);
    }
  }

  // -- inbound ----------------------------------------------------------

  void _onAccept(Socket socket) {
    final ip = socket.remoteAddress.address;
    if (!_ipAcceptAllowed(ip)) {
      server.events.emit('s2s-accept-rate-limit', ip);
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    if (_conns >= maxConnections ||
        (_connsByIp[ip] ?? 0) >= maxConnectionsPerIp) {
      server.events.emit('s2s-rate-limit', ip);
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    _recordAcceptForIp(ip);
    _conns++;
    _connsByIp[ip] = (_connsByIp[ip] ?? 0) + 1;
    socket.done.whenComplete(() {
      _conns--;
      final n = (_connsByIp[ip] ?? 1) - 1;
      if (n <= 0) {
        _connsByIp.remove(ip);
      } else {
        _connsByIp[ip] = n;
      }
    });
    _spawnIncoming(_SocketChannel(socket));
  }

  /// Externally-driven accept path for non-Socket transports (QUIC etc.).
  /// The caller owns the channel's lifetime and the IP-quota accounting;
  /// only the per-peer dialback state machine is wired here.
  void acceptChannel(S2sChannel channel, {String? clientIp}) {
    _spawnIncoming(channel);
  }

  void _spawnIncoming(S2sChannel channel) {
    final inc = _Incoming(
      localDomain: domain,
      secret: secret,
      peers: _peers,
      channel: channel,
      onStanza: server.routeRemoteInbound,
      maxStanzaSize: maxStanzaSize,
      serverTlsContext: serverTlsContext,
      requireEncryption: requireEncryption,
    );
    inc.onBidiAuthenticated = (remote, i) {
      // Adopt as the outbound channel for this peer. If we already have
      // an _Outgoing, prefer the bidi channel and let the redundant
      // outbound expire on its own.
      _bidiInbound[remote] = i;
    };
    _incoming.add(inc);
    inc.done.whenComplete(() {
      _incoming.remove(inc);
      // Drop any bidi registration that pointed at this connection.
      _bidiInbound.removeWhere((_, v) => identical(v, inc));
    });
    inc.start();
  }

  bool _ipAcceptAllowed(String ip) {
    final list = _acceptsByIp[ip];
    if (list == null) return true;
    final cutoff = DateTime.now().subtract(acceptWindow);
    list.removeWhere((t) => t.isBefore(cutoff));
    if (list.isEmpty) {
      _acceptsByIp.remove(ip);
      return true;
    }
    return list.length < maxAcceptsPerIp;
  }

  void _recordAcceptForIp(String ip) {
    final now = DateTime.now();
    final cutoff = now.subtract(acceptWindow);
    final list = _acceptsByIp.putIfAbsent(ip, () => <DateTime>[]);
    list.removeWhere((t) => t.isBefore(cutoff));
    list.add(now);
  }
}

/// Outbound originating-server connection. Sends `<db:result>KEY</db:result>`
/// to the peer; queues stanzas until the peer replies `type='valid'`.
class _Outgoing {
  _Outgoing({
    required this.localDomain,
    required this.remoteDomain,
    required this.peer,
    required this.secret,
    required this.maxStanzaSize,
    this.onStanza,
  });

  final String localDomain;
  final String remoteDomain;
  final S2SPeer peer;
  final String secret;
  final int maxStanzaSize;
  /// XEP-0288: peer-originated stanzas arriving on this outbound stream
  /// once we negotiated bidi. Forgery-checked: dispatched only when
  /// `from` matches [remoteDomain].
  final void Function(Element stanza, JID from)? onStanza;

  Socket? _socket;
  StreamSubscription<Uint8List>? _sub;
  Parser _parser = Parser();
  String? _streamId;
  bool _authenticated = false;
  bool get authenticated => _authenticated;
  /// XEP-0288 §2.1: peer advertised bidi in its stream features.
  bool _bidiAvailable = false;
  /// We sent `<bidi xmlns='urn:xmpp:bidi'/>` and the peer is treating
  /// this stream as bidirectional.
  bool _bidiActive = false;
  final List<Element> _queue = [];
  final Completer<void> _done = Completer<void>();
  Future<void> get done => _done.future;
  int _pendingBytes = 0;
  bool _policyViolated = false;

  /// STARTTLS state.
  /// `_tlsDone` flips after a successful `<proceed/>` upgrade. Until
  /// then, if [_shouldStartTls] is true we hold off on dialback /
  /// EXTERNAL until we see the peer's `<stream:features>`.
  bool _tlsDone = false;
  bool _awaitingFeatures = false;
  Timer? _featuresTimer;

  /// Try opportunistic STARTTLS (RFC 6120 §5) when we are NOT already
  /// doing XEP-0368 direct TLS but we DO have a client context to upgrade
  /// with. The peer either advertises `<starttls/>` (we upgrade) or it
  /// does not (we proceed with plain dialback).
  bool get _shouldStartTls =>
      !peer.tls && peer.clientContext != null && !_tlsDone;

  bool get _useSaslExternal =>
      peer.tls && peer.clientContext != null;

  void start() {
    () async {
      try {
        final Socket s = peer.tls
            ? await SecureSocket.connect(
                peer.host,
                peer.port,
                context: peer.clientContext,
                onBadCertificate: peer.onBadCertificate,
              )
            : await Socket.connect(peer.host, peer.port);
        _socket = s;
        _wireParser();
        _attachListener(s);
        _sendStreamHeader();
      } catch (_) {
        _markDone();
      }
    }();
  }

  void _wireParser() {
    _parser.onStart = (root) {
      _pendingBytes -= root.toString().length;
      if (_pendingBytes < 0) _pendingBytes = 0;
      _onStart(root);
    };
    _parser.onElement = (el) {
      _pendingBytes -= el.toString().length;
      if (_pendingBytes < 0) _pendingBytes = 0;
      _onElement(el);
    };
    _parser.onError = (e) {};
  }

  void _attachListener(Socket s) {
    _sub = s.listen(
      (b) {
        if (_policyViolated) return;
        try {
          _pendingBytes += b.length;
          _parser.write(utf8.decode(b));
        } catch (_) {}
        if (_pendingBytes > maxStanzaSize) {
          _policyViolated = true;
          _sendStreamError(_SocketChannel(s), 'policy-violation',
              'stanza exceeds maximum size of $maxStanzaSize chars');
          _markDone();
        }
      },
      onDone: _markDone,
      onError: (_) => _markDone(),
      cancelOnError: false,
    );
  }

  void _sendStreamHeader() {
    final hdr = '<?xml version="1.0"?><stream:stream '
        'xmlns="$_nsServer" xmlns:stream="$_nsStreams" '
        'xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain" '
        'version="1.0">';
    _socket?.add(utf8.encode(hdr));
  }

  void _onStart(Element root) {
    _streamId = root.attrs['id'];
    if (_shouldStartTls) {
      // Wait for `<stream:features>` to see if the peer offers
      // STARTTLS. Fall back to plain auth after 2s if no features
      // arrive (peer is non-RFC or doesn't support TLS).
      _awaitingFeatures = true;
      _featuresTimer = Timer(const Duration(seconds: 2), () {
        if (_awaitingFeatures && !_tlsDone) {
          _awaitingFeatures = false;
          _sendAuth();
        }
      });
      return;
    }
    _sendAuth();
  }

  void _sendAuth() {
    if (_useSaslExternal) {
      final payload = base64.encode(utf8.encode(localDomain));
      _socket?.add(utf8.encode(
        '<auth xmlns="$_nsSasl" mechanism="EXTERNAL">$payload</auth>',
      ));
      return;
    }
    final key = dialbackKey(
      secret,
      receiving: remoteDomain,
      originating: localDomain,
      streamId: _streamId ?? '',
    );
    final dbResult =
        '<db:result xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain">'
        '$key</db:result>';
    _socket?.add(utf8.encode(dbResult));
  }

  void _onElement(Element el) {
    // STARTTLS negotiation (RFC 6120 §5).
    if (_awaitingFeatures && el.localName == 'features') {
      _featuresTimer?.cancel();
      _featuresTimer = null;
      _awaitingFeatures = false;
      final hasTls = el.children.any(
        (c) => c is Element && c.localName == 'starttls' && c.getNS() == _nsTls,
      );
      // XEP-0288 §2.1: remember peer's bidi capability for after auth.
      _bidiAvailable = el.children.any(
        (c) => c is Element &&
            c.localName == 'bidi' &&
            c.getNS() == _nsBidiFeature,
      );
      if (hasTls) {
        _socket?.add(utf8.encode('<starttls xmlns="$_nsTls"/>'));
        return;
      }
      _sendAuth();
      return;
    }
    if (!_tlsDone &&
        el.localName == 'proceed' &&
        el.getNS() == _nsTls) {
      // Pause the listener so post-`<proceed/>` bytes (TLS ServerHello)
      // remain queued for SecureSocket.secure to consume via _detachRaw.
      _sub?.pause();
      unawaited(_upgradeTls());
      return;
    }
    if (!_tlsDone &&
        el.localName == 'failure' &&
        el.getNS() == _nsTls) {
      _markDone();
      return;
    }

    if (el.getNS() == _nsSasl) {
      if (el.localName == 'success') {
        _authenticated = true;
        _maybeSendBidi();
        for (final stanza in _queue) {
          _writeStanza(stanza);
        }
        _queue.clear();
      } else if (el.localName == 'failure') {
        _markDone();
      }
      return;
    }
    if (el.localName == 'result' && el.getNS() == _nsDb) {
      if (el.attrs['type'] == 'valid') {
        _authenticated = true;
        _maybeSendBidi();
        for (final stanza in _queue) {
          _writeStanza(stanza);
        }
        _queue.clear();
      } else {
        _markDone();
      }
    }
    // XEP-0288 §2.2: once bidi is active, peer-originated stanzas
    // (message / presence / iq) arriving on this outbound stream are
    // routed to the local server. Forgery guard: `from` must be on the
    // peer's domain.
    if (_bidiActive && _authenticated) {
      final cb = onStanza;
      if (cb == null) return;
      final name = el.localName;
      if (name != 'message' && name != 'presence' && name != 'iq') return;
      final fromAttr = el.attrs['from'];
      if (fromAttr == null) return;
      final JID fromJid;
      try {
        fromJid = parseJid(fromAttr);
      } catch (_) {
        return;
      }
      if (fromJid.domain != remoteDomain) return;
      cb(el, fromJid);
      return;
    }
    // The peer may send its own `<db:verify>` over a separate inbound
    // connection (handled by `_Incoming`). Anything else on this
    // OS→RS connection before auth is ignored.
  }

  /// XEP-0288 §2.2: if the peer advertised bidi in features, signal
  /// after authentication that we want this stream to be used in both
  /// directions.
  void _maybeSendBidi() {
    if (!_bidiAvailable || _bidiActive) return;
    _socket?.add(utf8.encode('<bidi xmlns="$_nsBidi"/>'));
    _bidiActive = true;
  }

  Future<void> _upgradeTls() async {
    final raw = _socket;
    if (raw == null) return;
    try {
      final secure = await SecureSocket.secure(
        raw,
        context: peer.clientContext,
        onBadCertificate: peer.onBadCertificate,
      );
      _socket = secure;
      _tlsDone = true;
      // RFC 6120 §5.4.3.3: stream MUST be restarted after STARTTLS.
      _parser = Parser();
      _wireParser();
      _pendingBytes = 0;
      _attachListener(secure);
      _sendStreamHeader();
    } catch (_) {
      _markDone();
    }
  }

  void send(Element stanza) {
    if (!_authenticated) {
      _queue.add(stanza);
      return;
    }
    _writeStanza(stanza);
  }

  void _writeStanza(Element stanza) {
    _socket?.add(utf8.encode(stanza.toString()));
  }

  Future<void> close() async {
    try {
      _socket?.add(utf8.encode('</stream:stream>'));
    } catch (_) {}
    try {
      await _socket?.close();
    } catch (_) {}
    _markDone();
  }

  void _markDone() {
    if (!_done.isCompleted) _done.complete();
  }
}

/// Inbound receiving-server connection. Reads the peer's stream header
/// and dispatches on whichever dialback element arrives first:
///
/// * `<db:result>` → the peer wants us to authenticate them. We open a
///   verify socket to the peer's authoritative host (via `_peers`),
///   relay the key, and only on `type='valid'` reply `<db:result valid/>`
///   on this socket and start routing stanzas from this peer.
/// * `<db:verify>` → the peer is verifying a key WE generated on some
///   OS→peer connection. We recompute from our own secret and respond
///   `<db:verify valid/>`/`invalid/>`, then close: per XEP-0220 the
///   verify connection is single-purpose.
class _Incoming {
  _Incoming({
    required this.localDomain,
    required this.secret,
    required this.peers,
    required S2sChannel channel,
    required this.onStanza,
    required this.maxStanzaSize,
    this.serverTlsContext,
    this.requireEncryption = false,
  }) : _channel = channel;

  final String localDomain;
  final String secret;
  final Map<String, S2SPeer> peers;
  S2sChannel _channel;
  StreamSubscription<List<int>>? _sub;
  final void Function(Element stanza, JID from) onStanza;
  final int maxStanzaSize;
  final SecurityContext? serverTlsContext;
  final bool requireEncryption;

  Parser _parser = Parser();
  late String _streamId;
  String? _authenticatedAs;
  final Completer<void> _done = Completer<void>();
  Future<void> get done => _done.future;
  int _pendingBytes = 0;
  bool _policyViolated = false;
  bool _tlsNegotiated = false;
  /// XEP-0288: peer sent `<bidi xmlns='urn:xmpp:bidi'/>` on this
  /// inbound stream. Activated regardless of authentication state; the
  /// S2SManager only adopts us as an outbound channel for the peer once
  /// dialback / SASL-EXTERNAL completes (see [bidiAccepted] check in
  /// [_handleResult] / [_handleSaslAuth]).
  bool _bidiAccepted = false;
  /// Set by S2SManager._spawnIncoming so the inbound connection can
  /// register itself in `_bidiInbound` once both bidi-accepted AND
  /// dialback-verified are true. Optional — when null, bidi acceptance
  /// is a no-op (still spec-conformant: we may choose not to honour
  /// bidi requests).
  void Function(String remoteDomain, _Incoming inc)? onBidiAuthenticated;

  bool get authenticated => _authenticatedAs != null;
  String? get authenticatedAs => _authenticatedAs;

  /// Write a stanza out on this inbound connection. Used by
  /// S2SManager._sendVia when XEP-0288 bidi is active for this peer.
  void writeStanza(Element stanza) {
    _channel.add(utf8.encode(stanza.toString()));
  }

  bool get _isEncrypted => _channel.isEncrypted;
  bool get _canOfferStartTls =>
      serverTlsContext != null &&
      _channel.canStartTls &&
      !_isEncrypted &&
      !_tlsNegotiated;

  void start() {
    _streamId = 's2s-${DateTime.now().microsecondsSinceEpoch}';
    _wireParser();
    _attachListener(_channel);
  }

  void _wireParser() {
    _parser.onStart = (root) {
      _pendingBytes -= root.toString().length;
      if (_pendingBytes < 0) _pendingBytes = 0;
      _onStart(root);
    };
    _parser.onElement = (el) {
      _pendingBytes -= el.toString().length;
      if (_pendingBytes < 0) _pendingBytes = 0;
      _onElement(el);
    };
    _parser.onError = (e) {};
  }

  void _attachListener(S2sChannel s) {
    _sub = s.listen(
      (b) {
        if (_policyViolated) return;
        try {
          _pendingBytes += b.length;
          _parser.write(utf8.decode(b));
        } catch (_) {}
        if (_pendingBytes > maxStanzaSize) {
          _policyViolated = true;
          _sendStreamError(s, 'policy-violation',
              'stanza exceeds maximum size of $maxStanzaSize chars');
          _markDone();
        }
      },
      onDone: _markDone,
      onError: (_) => _markDone(),
    );
  }

  void _onStart(Element root) {
    final from = root.attrs['from'] ?? '';
    final hdr = '<?xml version="1.0"?><stream:stream '
        'xmlns="$_nsServer" xmlns:stream="$_nsStreams" '
        'xmlns:db="$_nsDb" from="$localDomain" to="$from" '
        'id="$_streamId" version="1.0">';
    _channel.add(utf8.encode(hdr));
    // XEP-0220 §2.6: always advertise dialback support in the inbound
    // stream features (both pre- and post-TLS), and offer STARTTLS as
    // long as we still can. After TLS+restart the stream is encrypted
    // so we drop <starttls/> from the offer but keep <dialback/> so
    // the peer knows to proceed with <db:result/>.
    final buf = StringBuffer('<stream:features xmlns:stream="$_nsStreams">');
    if (_canOfferStartTls) {
      final required = requireEncryption ? '<required/>' : '';
      buf.write('<starttls xmlns="$_nsTls">$required</starttls>');
    }
    if (!requireEncryption || _isEncrypted) {
      buf.write('<dialback xmlns="urn:xmpp:features:dialback"/>');
      // XEP-0288 §2.1: advertise bidi capability. We accept it
      // unconditionally (no toggle yet) once the channel is acceptable
      // for authentication.
      buf.write('<bidi xmlns="$_nsBidiFeature"/>');
    }
    buf.write('</stream:features>');
    _channel.add(utf8.encode(buf.toString()));
  }

  void _onElement(Element el) {
    if (!_tlsNegotiated &&
        el.localName == 'starttls' &&
        el.getNS() == _nsTls) {
      // Pause so post-`<starttls/>` bytes (TLS ClientHello) remain in
      // the socket queue for secureServer.
      _sub?.pause();
      unawaited(_handleStartTls());
      return;
    }
    // If encryption is required, refuse auth / dialback over a plain
    // socket. RFC 6120 §5.4.2.2 — server SHOULD respond with
    // `<policy-violation/>` stream error.
    if (requireEncryption && !_isEncrypted &&
        ((el.getNS() == _nsSasl && el.localName == 'auth') ||
            (el.getNS() == _nsDb &&
                (el.localName == 'result' || el.localName == 'verify')))) {
      _sendStreamError(_channel, 'policy-violation',
          'TLS is required for this server');
      _markDone();
      return;
    }
    if (el.getNS() == _nsSasl && el.localName == 'auth') {
      _handleSaslAuth(el);
      return;
    }
    // XEP-0288 §2.2: peer signals that this connection should be used
    // bidirectionally. Spec says SHOULD be sent immediately after the
    // initial features but we accept it any time before authentication
    // or while authenticated.
    if (el.localName == 'bidi' && el.getNS() == _nsBidi) {
      _bidiAccepted = true;
      _maybeRegisterBidi();
      return;
    }
    if (el.getNS() == _nsDb) {
      if (el.localName == 'verify') {
        _handleVerifyRequest(el);
        return;
      }
      if (el.localName == 'result') {
        _handleResult(el);
        return;
      }
    }

    final authedDomain = _authenticatedAs;
    if (authedDomain == null) return;
    final from = el.attrs['from'];
    if (from == null) return;
    final fromJid = parseJid(from);
    // Forgery guard: stanza `from` domain must match the dialback-verified
    // peer identity.
    if (fromJid.domain != authedDomain) return;
    onStanza(el, fromJid);
  }

  /// Inbound `<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism=
  /// 'EXTERNAL'>BASE64(domain)</auth>` (RFC 6120 §13.8). Valid only when
  /// the socket is TLS-secured and the peer presented a client cert whose
  /// CN matches the claimed domain. On success we authenticate this
  /// connection without dialback.
  void _handleSaslAuth(Element el) {
    final mech = el.attrs['mechanism'];
    if (mech != 'EXTERNAL') {
      _channel.add(utf8.encode(
        '<failure xmlns="$_nsSasl"><invalid-mechanism/></failure>',
      ));
      return;
    }
    if (!_channel.isEncrypted) {
      _channel.add(utf8.encode(
        '<failure xmlns="$_nsSasl"><encryption-required/></failure>',
      ));
      return;
    }
    String claimed;
    try {
      claimed = utf8.decode(base64.decode(el.text.trim()));
    } catch (_) {
      _channel.add(utf8.encode(
        '<failure xmlns="$_nsSasl"><malformed-request/></failure>',
      ));
      return;
    }
    final cert = _channel.peerCertificate;
    final cn = cert == null ? null : _subjectCN(cert.subject);
    if (cn == null || cn != claimed) {
      _channel.add(utf8.encode(
        '<failure xmlns="$_nsSasl"><not-authorized/></failure>',
      ));
      _close();
      return;
    }
    _authenticatedAs = claimed;
    _channel.add(utf8.encode('<success xmlns="$_nsSasl"/>'));
    _maybeRegisterBidi();
  }

  /// Inbound `<db:verify from=peer to=us id=PEER_STREAM_ID>KEY</db:verify>`.
  /// The peer is asking us to confirm a key WE issued. Recompute with
  /// our own secret; respond inline; close (verify connection is
  /// single-purpose per XEP-0220 §2.4).
  void _handleVerifyRequest(Element el) {
    final from = el.attrs['from'];
    final to = el.attrs['to'];
    final id = el.attrs['id'];
    final got = el.text;
    if (from == null || to == null || id == null || got.isEmpty) {
      _reject();
      return;
    }
    // The key was originally sent on a connection FROM us TO `from`:
    // `<db:result from=us to=from>KEY</db:result>`. Per XEP-0185 the
    // HMAC string is "${receiving} ${originating} ${stream_id}", i.e.
    // "from to id" with the args of THIS verify request.
    final expected = dialbackKey(
      secret,
      receiving: from,
      originating: to,
      streamId: id,
    );
    final type = (got == expected) ? 'valid' : 'invalid';
    _channel.add(utf8.encode(
      '<db:verify xmlns:db="$_nsDb" from="$to" to="$from" id="$id" '
      'type="$type"/>',
    ));
    _close();
  }

  /// Inbound `<db:result from=peer to=us>KEY</db:result>`. Open a
  /// separate verify socket to the peer's authoritative host, relay the
  /// key, await `<db:verify valid/>` and then reply on THIS _socket.
  void _handleResult(Element el) {
    final from = el.attrs['from'];
    final to = el.attrs['to'];
    final key = el.text;
    if (from == null || to == null || key.isEmpty) {
      _reject();
      return;
    }
    final peer = peers[from];
    if (peer == null) {
      // No authoritative endpoint to verify against — refuse.
      _channel.add(utf8.encode(
        '<db:result xmlns:db="$_nsDb" from="$to" to="$from" type="invalid"/>',
      ));
      _close();
      return;
    }

    () async {
      bool valid;
      try {
        valid = await _verifyOut(
          peer: peer,
          localDomain: to,
          remoteDomain: from,
          streamId: _streamId,
          key: key,
        ).timeout(const Duration(seconds: 5), onTimeout: () => false);
      } catch (_) {
        valid = false;
      }
      if (valid) {
        _authenticatedAs = from;
        _channel.add(utf8.encode(
          '<db:result xmlns:db="$_nsDb" from="$to" to="$from" type="valid"/>',
        ));
        _maybeRegisterBidi();
      } else {
        _channel.add(utf8.encode(
          '<db:result xmlns:db="$_nsDb" from="$to" to="$from" type="invalid"/>',
        ));
        _close();
      }
    }();
  }

  void _reject() {
    () async {
      await _close();
    }();
  }

  Future<void> _close() async {
    try {
      _channel.add(utf8.encode('</stream:stream>'));
    } catch (_) {}
    try {
      await _channel.close();
    } catch (_) {}
    _markDone();
  }

  Future<void> close() => _close();

  Future<void> _handleStartTls() async {
    final ctx = serverTlsContext;
    if (ctx == null || !_channel.canStartTls) {
      _channel.add(utf8.encode('<failure xmlns="$_nsTls"/>'));
      _markDone();
      return;
    }
    try {
      _channel.add(utf8.encode('<proceed xmlns="$_nsTls"/>'));
      await _channel.flush();
      _channel = await _channel.startTls(ctx);
      _tlsNegotiated = true;
      // RFC 6120 §5.4.3.3: stream restart after STARTTLS.
      _parser = Parser();
      _pendingBytes = 0;
      _wireParser();
      _attachListener(_channel);
      // New stream id for the post-TLS stream.
      _streamId = 's2s-${DateTime.now().microsecondsSinceEpoch}';
    } catch (_) {
      _markDone();
    }
  }

  void _markDone() {
    if (!_done.isCompleted) _done.complete();
  }

  /// XEP-0288 registration is a two-condition AND: peer sent `<bidi/>`
  /// AND we authenticated their domain. Whichever event happens second
  /// invokes this helper to actually adopt the connection as an
  /// outbound channel.
  void _maybeRegisterBidi() {
    final cb = onBidiAuthenticated;
    final authed = _authenticatedAs;
    if (cb == null || !_bidiAccepted || authed == null) return;
    cb(authed, this);
  }
}

/// Write a best-effort `<stream:error><condition/><text/></stream:error>`
/// followed by `</stream:stream>` on [s]. Swallows IO errors — the
/// caller is closing the channel anyway.
void _sendStreamError(S2sChannel s, String condition, String text) {
  try {
    final body = '<stream:error>'
        '<$condition xmlns="urn:ietf:params:xml:ns:xmpp-streams"/>'
        '<text xmlns="urn:ietf:params:xml:ns:xmpp-streams" xml:lang="en">'
        '$text</text>'
        '</stream:error>'
        '</stream:stream>';
    s.add(utf8.encode(body));
  } catch (_) {}
}

/// One-shot verify-out: open a fresh socket to [peer], stream-up,
/// opportunistically STARTTLS if the peer advertises it and we have a
/// `clientContext`, then send `<db:verify ...>KEY</db:verify>` and wait
/// for the peer's `<db:verify type=valid|invalid/>` reply. Resolves
/// `true` iff the peer reports `type='valid'`.
Future<bool> _verifyOut({
  required S2SPeer peer,
  required String localDomain,
  required String remoteDomain,
  required String streamId,
  required String key,
}) async {
  final completer = Completer<bool>();
  Socket? sock;
  try {
    sock = peer.tls
        ? await SecureSocket.connect(
            peer.host,
            peer.port,
            context: peer.clientContext,
            onBadCertificate: peer.onBadCertificate,
          )
        : await Socket.connect(peer.host, peer.port);
  } catch (_) {
    return false;
  }

  String streamHeader() => '<?xml version="1.0"?><stream:stream '
      'xmlns="$_nsServer" xmlns:stream="$_nsStreams" '
      'xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain" '
      'version="1.0">';

  bool tlsDone = peer.tls;
  bool awaitingFeatures = !peer.tls && peer.clientContext != null;
  bool sentVerify = false;
  StreamSubscription<Uint8List>? sub;
  Parser parser = Parser();
  Timer? featuresTimer;

  void sendVerify() {
    if (sentVerify || completer.isCompleted) return;
    sentVerify = true;
    sock!.add(utf8.encode(
      '<db:verify xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain" '
      'id="$streamId">$key</db:verify>',
    ));
  }

  void completeWith(bool v) {
    if (!completer.isCompleted) completer.complete(v);
  }

  void attachListener(Socket s) {
    sub = s.listen(
      (b) {
        try {
          parser.write(utf8.decode(b));
        } catch (_) {}
      },
      onDone: () => completeWith(false),
      onError: (_) => completeWith(false),
      cancelOnError: false,
    );
  }

  Future<void> upgradeTls() async {
    try {
      final secure = await SecureSocket.secure(
        sock!,
        context: peer.clientContext,
        onBadCertificate: peer.onBadCertificate,
      );
      sock = secure;
      tlsDone = true;
      // RFC 6120 §5.4.3.3: stream restart after STARTTLS.
      parser = Parser();
      parser.onError = (_) {};
      parser.onStart = (_) {
        sendVerify();
      };
      parser.onElement = (el) {
        if (el.localName == 'verify' && el.getNS() == _nsDb) {
          completeWith(el.attrs['type'] == 'valid');
        }
      };
      attachListener(secure);
      secure.add(utf8.encode(streamHeader()));
    } catch (_) {
      completeWith(false);
    }
  }

  parser.onError = (_) {};
  parser.onStart = (_) {
    if (!awaitingFeatures) sendVerify();
  };
  parser.onElement = (el) {
    if (awaitingFeatures && el.localName == 'features') {
      featuresTimer?.cancel();
      awaitingFeatures = false;
      final hasTls = el.children.any(
        (c) =>
            c is Element && c.localName == 'starttls' && c.getNS() == _nsTls,
      );
      if (hasTls) {
        sock!.add(utf8.encode('<starttls xmlns="$_nsTls"/>'));
        return;
      }
      sendVerify();
      return;
    }
    if (!tlsDone && el.localName == 'proceed' && el.getNS() == _nsTls) {
      // Pause synchronously so TLS handshake bytes reach
      // SecureSocket.secure (see C19 notes).
      sub?.pause();
      unawaited(upgradeTls());
      return;
    }
    if (!tlsDone && el.localName == 'failure' && el.getNS() == _nsTls) {
      completeWith(false);
      return;
    }
    if (el.localName == 'verify' && el.getNS() == _nsDb) {
      completeWith(el.attrs['type'] == 'valid');
    }
  };

  attachListener(sock!);

  if (awaitingFeatures) {
    // Fall back to plain `<db:verify>` if peer is non-RFC and never
    // sends `<stream:features>`.
    featuresTimer = Timer(const Duration(seconds: 2), () {
      if (awaitingFeatures && !sentVerify) {
        awaitingFeatures = false;
        sendVerify();
      }
    });
  }

  sock!.add(utf8.encode(streamHeader()));

  final ok = await completer.future;
  featuresTimer?.cancel();
  try {
    sock!.add(utf8.encode('</stream:stream>'));
  } catch (_) {}
  try {
    await sock!.close();
  } catch (_) {}
  return ok;
}
