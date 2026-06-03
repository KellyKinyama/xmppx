// Minimal cluster fabric for xmppx_server.
//
// Topology: full-mesh, peer-to-peer. Each node listens on a TCP port and
// dials every configured peer. Duplicate connections (both sides dial)
// are resolved deterministically by node id (the lower id wins).
//
// Wire framing: 4-byte big-endian length prefix + UTF-8 JSON envelope.
//
// Envelope types:
//   {type:'hello',      node, token}
//   {type:'hello-ack',  node, sessions:[bare-jid,...]}
//   {type:'bound',      node, jid:bare-jid}
//   {type:'unbound',    node, jid:bare-jid}
//   {type:'route',      stanza:'<message …/>'}
//
// Cluster gossips presence (bound/unbound) on every Server.events
// `session-bound`/`session-unbound`. The receiving node updates its
// remote-binding map; outgoing stanzas addressed to a bare JID owned by
// a peer are wrapped in a `route` envelope and re-injected on the peer
// via Server.inject().
//
// THIS IS NOT TLS-PROTECTED. Deploy inside a private network or wrap
// the cluster port with WireGuard / Tailscale / a service-mesh sidecar.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// A peer address known to this node.
class ClusterPeer {
  const ClusterPeer({required this.nodeId, required this.host, required this.port});
  final String nodeId;
  final String host;
  final int port;
}

class ClusterNode implements RemoteRouter {
  ClusterNode({
    required this.server,
    required this.nodeId,
    required this.listenHost,
    required this.listenPort,
    required this.peers,
    required this.sharedSecret,
    this.dialRetry = const Duration(seconds: 1),
  }) {
    server.clusterRouter = this;
    server.events.on('session-bound', (Object? jid, [Object? _]) {
      if (jid is JID) _onLocalBound(jid.bare().toString());
    });
    server.events.on('session-unbound', (Object? jid, [Object? _]) {
      if (jid is JID) _onLocalUnbound(jid.bare().toString());
    });
  }

  final Server server;
  final String nodeId;
  final String listenHost;
  final int listenPort;
  final List<ClusterPeer> peers;
  final String sharedSecret;
  final Duration dialRetry;

  ServerSocket? _listener;
  int get listenBoundPort => _listener?.port ?? 0;

  /// Active peer links keyed by remote nodeId.
  final Map<String, _PeerLink> _links = {};

  /// Node-ids of every currently-ready peer link. Stable across calls.
  Set<String> get connectedPeerIds =>
      {for (final e in _links.entries) if (e.value.ready) e.key};

  /// `bareJid → set of remote nodeIds that host a session for it`.
  final Map<String, Set<String>> _remoteBindings = {};

  bool _stopped = false;

  Future<void> start() async {
    final ss = await ServerSocket.bind(listenHost, listenPort);
    _listener = ss;
    ss.listen(_accept);
    for (final p in peers) {
      if (p.nodeId == nodeId) continue;
      unawaited(_dial(p));
    }
  }

  Future<void> stop() async {
    _stopped = true;
    server.clusterRouter = null;
    final ss = _listener;
    _listener = null;
    await ss?.close();
    for (final l in _links.values.toList()) {
      l.close();
    }
    _links.clear();
    _remoteBindings.clear();
  }

  // -- RemoteRouter --------------------------------------------------------

  @override
  bool hasRemoteBinding(String bareJid) {
    final s = _remoteBindings[bareJid];
    return s != null && s.isNotEmpty;
  }

  @override
  Future<bool> deliver(Element stanza) async {
    final to = stanza.attrs['to'];
    if (to == null) return false;
    final bare = parseJid(to).bare().toString();
    final owners = _remoteBindings[bare];
    if (owners == null || owners.isEmpty) return false;
    // Pick the first peer that owns this bare JID and has a live link.
    for (final id in owners) {
      final link = _links[id];
      if (link == null || !link.ready) continue;
      link.send({'type': 'route', 'stanza': stanza.toString()});
      return true;
    }
    return false;
  }

  // -- presence gossip -----------------------------------------------------

  void _onLocalBound(String bareJid) {
    for (final link in _links.values) {
      if (link.ready) {
        link.send({'type': 'bound', 'node': nodeId, 'jid': bareJid});
      }
    }
  }

  void _onLocalUnbound(String bareJid) {
    // Re-check that no other local session is still bound (multiple
    // resources on the same bare JID).
    final stillLocal = server.sessions
        .any((s) => s.boundJid?.bare().toString() == bareJid);
    if (stillLocal) return;
    for (final link in _links.values) {
      if (link.ready) {
        link.send({'type': 'unbound', 'node': nodeId, 'jid': bareJid});
      }
    }
  }

  Iterable<String> _localBareJids() sync* {
    final seen = <String>{};
    for (final s in server.sessions) {
      final j = s.boundJid;
      if (j == null) continue;
      final bare = j.bare().toString();
      if (seen.add(bare)) yield bare;
    }
  }

  // -- accept / dial -------------------------------------------------------

  void _accept(Socket socket) {
    final link = _PeerLink(
      remoteNodeId: null,
      socket: socket,
      inbound: true,
      owner: this,
    );
    link.startReader();
  }

  Future<void> _dial(ClusterPeer p) async {
    while (!_stopped) {
      try {
        final socket = await Socket.connect(
          p.host,
          p.port,
          timeout: const Duration(seconds: 3),
        );
        socket.setOption(SocketOption.tcpNoDelay, true);
        final link = _PeerLink(
          remoteNodeId: p.nodeId,
          socket: socket,
          inbound: false,
          owner: this,
        );
        link.startReader();
        // Send hello immediately.
        link.send({
          'type': 'hello',
          'node': nodeId,
          'token': sharedSecret,
        });
        await link.closed;
      } catch (_) {
        // fall through to retry
      }
      if (_stopped) return;
      await Future<void>.delayed(dialRetry);
    }
  }

  void _onHello(_PeerLink link, String remoteId, String token) {
    if (token != sharedSecret) {
      link.close();
      return;
    }
    link.remoteNodeId = remoteId;
    // Conflict resolution: if we already have a link to this node, keep
    // the one initiated by the lower-id side.
    final existing = _links[remoteId];
    if (existing != null && existing != link) {
      final keepNew = _shouldKeepNew(existing, link);
      if (keepNew) {
        existing.close();
      } else {
        link.close();
        return;
      }
    }
    _links[remoteId] = link;
    link.ready = true;
    // Reply with hello-ack including our current local session snapshot.
    link.send({
      'type': 'hello-ack',
      'node': nodeId,
      'sessions': _localBareJids().toList(),
    });
  }

  bool _shouldKeepNew(_PeerLink existing, _PeerLink fresh) {
    // Prefer connection initiated by the node with the lower id.
    // For inbound links the initiator is the remote; for outbound it's us.
    final existingInitiator =
        existing.inbound ? existing.remoteNodeId : nodeId;
    final freshInitiator = fresh.inbound ? fresh.remoteNodeId : nodeId;
    if (existingInitiator == null || freshInitiator == null) return true;
    return freshInitiator.compareTo(existingInitiator) < 0;
  }

  void _onHelloAck(_PeerLink link, String remoteId, List<String> sessions) {
    link.remoteNodeId = remoteId;
    _links[remoteId] = link;
    link.ready = true;
    for (final bare in sessions) {
      _remoteBindings.putIfAbsent(bare, () => <String>{}).add(remoteId);
    }
    // Catch-up: tell the peer about our own bindings.
    for (final bare in _localBareJids()) {
      link.send({'type': 'bound', 'node': nodeId, 'jid': bare});
    }
  }

  void _onBound(String remoteId, String bare) {
    _remoteBindings.putIfAbsent(bare, () => <String>{}).add(remoteId);
  }

  void _onUnbound(String remoteId, String bare) {
    final s = _remoteBindings[bare];
    if (s == null) return;
    s.remove(remoteId);
    if (s.isEmpty) _remoteBindings.remove(bare);
  }

  void _onRoute(String stanzaXml) {
    final el = _parseSingleStanza(stanzaXml);
    if (el == null) return;
    final from = el.attrs['from'];
    if (from == null) return;
    server.inject(el, parseJid(from));
  }

  void _onPeerLost(_PeerLink link) {
    final id = link.remoteNodeId;
    if (id != null && identical(_links[id], link)) {
      _links.remove(id);
      // Drop every remote binding owned exclusively by this peer.
      final emptied = <String>[];
      _remoteBindings.forEach((bare, owners) {
        owners.remove(id);
        if (owners.isEmpty) emptied.add(bare);
      });
      for (final b in emptied) {
        _remoteBindings.remove(b);
      }
    }
  }
}

// -- one peer link --------------------------------------------------------

class _PeerLink {
  _PeerLink({
    required this.remoteNodeId,
    required this.socket,
    required this.inbound,
    required this.owner,
  });

  String? remoteNodeId;
  final Socket socket;
  final bool inbound;
  final ClusterNode owner;
  bool ready = false;

  final BytesBuilder _buf = BytesBuilder();
  final Completer<void> _closedCompleter = Completer<void>();
  Future<void> get closed => _closedCompleter.future;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      socket.destroy();
    } catch (_) {}
    if (!_closedCompleter.isCompleted) _closedCompleter.complete();
    owner._onPeerLost(this);
  }

  void startReader() {
    socket.listen(
      _onChunk,
      onError: (_) => close(),
      onDone: close,
      cancelOnError: true,
    );
  }

  void send(Map<String, Object?> envelope) {
    if (_closed) return;
    final bytes = utf8.encode(jsonEncode(envelope));
    final header = ByteData(4)..setUint32(0, bytes.length, Endian.big);
    try {
      socket.add(header.buffer.asUint8List());
      socket.add(bytes);
    } catch (_) {
      close();
    }
  }

  void _onChunk(List<int> chunk) {
    _buf.add(chunk);
    while (true) {
      final bytes = _buf.toBytes();
      if (bytes.length < 4) return;
      final len = ByteData.sublistView(bytes, 0, 4).getUint32(0, Endian.big);
      if (len > 16 * 1024 * 1024) {
        close();
        return;
      }
      if (bytes.length < 4 + len) return;
      final payload = Uint8List.sublistView(bytes, 4, 4 + len);
      final rest = Uint8List.sublistView(bytes, 4 + len);
      _buf
        ..clear()
        ..add(rest);
      try {
        final env = jsonDecode(utf8.decode(payload)) as Map<String, Object?>;
        _dispatch(env);
      } catch (_) {
        close();
        return;
      }
    }
  }

  void _dispatch(Map<String, Object?> env) {
    switch (env['type']) {
      case 'hello':
        owner._onHello(
          this,
          (env['node'] as String?) ?? '',
          (env['token'] as String?) ?? '',
        );
      case 'hello-ack':
        owner._onHelloAck(
          this,
          (env['node'] as String?) ?? '',
          ((env['sessions'] as List?) ?? const [])
              .whereType<String>()
              .toList(),
        );
      case 'bound':
        final id = env['node'] as String?;
        final jid = env['jid'] as String?;
        if (id != null && jid != null) owner._onBound(id, jid);
      case 'unbound':
        final id = env['node'] as String?;
        final jid = env['jid'] as String?;
        if (id != null && jid != null) owner._onUnbound(id, jid);
      case 'route':
        final s = env['stanza'] as String?;
        if (s != null) owner._onRoute(s);
    }
  }
}

// -- stanza parsing -------------------------------------------------------

Element? _parseSingleStanza(String xml) {
  Element? out;
  final p = Parser()..onElement = (el) => out ??= el;
  p.write('<r>');
  p.write(xml);
  p.write('</r>');
  return out;
}
