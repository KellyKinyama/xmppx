// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_xml/xmppx_xml.dart';
import 'package:xmppx_jid/xmppx_jid.dart';

import 'remote_router.dart';
import 'server.dart';

/// Minimal TCP cluster transport implementing [RemoteRouter].
///
/// Wire protocol is line-delimited UTF-8. Each line is one frame:
///
///     BIND<TAB>bare-jid
///     UNBIND<TAB>bare-jid
///     STANZA<TAB>single-line-xml-stanza
///     HELLO<TAB>node-id
///
/// On startup each node:
///   1. Binds a TCP listener for inbound peer connections.
///   2. Dials every seed in [seeds] for outbound peer connections.
///   3. Sends a HELLO frame followed by one BIND per locally-bound bare
///      JID, so the peer learns our current presence map.
///   4. Subscribes to its [Server]'s `session-bound` /
///      `session-unbound` events and gossips them as BIND / UNBIND.
///
/// The router is intentionally narrow: no quorum, no leader election,
/// no message ordering guarantees — just enough to let a stanza
/// addressed to a JID bound on node B reach node B when the sender is
/// on node A. Good enough to take a 2- or 3-node deployment past the
/// single-process cap; not a Raft replacement.
class TcpClusterRouter implements RemoteRouter {
  TcpClusterRouter({
    required this.nodeId,
    required this.bindAddress,
    required this.bindPort,
    this.seeds = const <(String, int)>[],
  });

  final String nodeId;
  final String bindAddress;
  final int bindPort;
  final List<(String, int)> seeds;

  Server? _server;
  ServerSocket? _listener;
  final Set<_PeerLink> _peers = <_PeerLink>{};

  /// Remote bare-JID → set of peer node-ids that have advertised a binding.
  final Map<String, Set<String>> _remoteBindings = <String, Set<String>>{};

  bool _closed = false;

  int get boundPort => _listener?.port ?? bindPort;
  int get peerCount => _peers.length;
  Iterable<String> get remoteBareJids => _remoteBindings.keys;

  /// Bind the listener, dial the seeds, and attach the router to
  /// [server]. After this returns, [server.clusterRouter] should be
  /// set to `this` by the caller (or via the [Server] ctor).
  Future<void> start(Server server) async {
    _server = server;
    _listener = await ServerSocket.bind(bindAddress, bindPort);
    _listener!.listen(_acceptInbound, onError: (_) {});

    server.events.on('session-bound', (Object? payload, [Object? _]) {
      final bare = _bareOf(payload);
      if (bare != null) _broadcast('BIND\t$bare');
    });
    server.events.on('session-unbound', (Object? payload, [Object? _]) {
      final bare = _bareOf(payload);
      if (bare != null && !_hasLocalBinding(bare)) {
        _broadcast('UNBIND\t$bare');
      }
    });

    for (final seed in seeds) {
      unawaited(_dialSeed(seed.$1, seed.$2));
    }
  }

  Future<void> close() async {
    _closed = true;
    final listener = _listener;
    _listener = null;
    if (listener != null) await listener.close();
    for (final p in List.of(_peers)) {
      p.close();
    }
    _peers.clear();
    _remoteBindings.clear();
  }

  @override
  bool hasRemoteBinding(String bareJid) =>
      _remoteBindings.containsKey(bareJid);

  @override
  Future<bool> deliver(Element stanza) async {
    final to = stanza.attrs['to'];
    if (to == null) return false;
    final bare = _bareJid(to);
    final owners = _remoteBindings[bare];
    if (owners == null || owners.isEmpty) return false;
    // Send to every peer that has a binding for that bare JID. Cheap
    // duplicate-delivery is preferred over silent loss; receiver-side
    // local routing dedupes naturally (one local fanout per resource).
    final line = 'STANZA\t${stanza.toString()}';
    var sent = false;
    for (final p in _peers) {
      if (owners.contains(p.peerId)) {
        p.send(line);
        sent = true;
      }
    }
    return sent;
  }

  // ---- internals ----

  void _acceptInbound(Socket socket) {
    if (_closed) {
      socket.destroy();
      return;
    }
    final link = _PeerLink(socket, _onLine, _onPeerLost);
    _peers.add(link);
    link.send('HELLO\t$nodeId');
    _sendLocalBindings(link);
  }

  Future<void> _dialSeed(String host, int port) async {
    if (_closed) return;
    try {
      final socket = await Socket.connect(host, port,
          timeout: const Duration(seconds: 3));
      _acceptInbound(socket);
    } catch (_) {
      // Silent: seeds may come online later. A production transport
      // would schedule retries; out of scope here.
    }
  }

  void _broadcast(String line) {
    for (final p in _peers) {
      p.send(line);
    }
  }

  void _sendLocalBindings(_PeerLink link) {
    final s = _server;
    if (s == null) return;
    final seen = <String>{};
    for (final session in s.sessions) {
      final j = session.boundJid;
      if (j == null) continue;
      final bare = j.bare().toString();
      if (seen.add(bare)) link.send('BIND\t$bare');
    }
  }

  bool _hasLocalBinding(String bare) {
    final s = _server;
    if (s == null) return false;
    for (final session in s.sessions) {
      final j = session.boundJid;
      if (j != null && j.bare().toString() == bare) return true;
    }
    return false;
  }

  void _onPeerLost(_PeerLink link) {
    _peers.remove(link);
    final id = link.peerId;
    if (id == null) return;
    final stale = <String>[];
    for (final entry in _remoteBindings.entries) {
      if (entry.value.remove(id) && entry.value.isEmpty) {
        stale.add(entry.key);
      }
    }
    for (final k in stale) {
      _remoteBindings.remove(k);
    }
  }

  void _onLine(_PeerLink link, String line) {
    final tab = line.indexOf('\t');
    if (tab < 0) return;
    final op = line.substring(0, tab);
    final arg = line.substring(tab + 1);
    switch (op) {
      case 'HELLO':
        link.peerId = arg;
        break;
      case 'BIND':
        final id = link.peerId;
        if (id == null) return;
        _remoteBindings.putIfAbsent(arg, () => <String>{}).add(id);
        break;
      case 'UNBIND':
        final id = link.peerId;
        if (id == null) return;
        final set = _remoteBindings[arg];
        if (set != null) {
          set.remove(id);
          if (set.isEmpty) _remoteBindings.remove(arg);
        }
        break;
      case 'STANZA':
        _injectStanza(arg);
        break;
    }
  }

  void _injectStanza(String xml) {
    final server = _server;
    if (server == null) return;
    final wrapped = '<r xmlns="jabber:server">$xml</r>';
    final parser = Parser();
    Element? stanza;
    parser.onElement = (e) => stanza ??= e;
    parser.write(wrapped);
    final el = stanza;
    if (el == null) return;
    final from = el.attrs['from'];
    if (from == null) return;
    server.inject(el, parseJid(from));
  }
}

class _PeerLink {
  _PeerLink(this._socket, this._onLine, this._onClose) {
    _socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .listen(_onData, onError: (_) => close(), onDone: close);
  }

  final Socket _socket;
  final void Function(_PeerLink, String) _onLine;
  final void Function(_PeerLink) _onClose;

  String? peerId;
  final StringBuffer _buf = StringBuffer();
  bool _closed = false;

  void send(String line) {
    if (_closed) return;
    try {
      _socket.add(utf8.encode('$line\n'));
    } catch (_) {
      close();
    }
  }

  void _onData(String chunk) {
    _buf.write(chunk);
    var s = _buf.toString();
    var start = 0;
    var idx = s.indexOf('\n', start);
    while (idx >= 0) {
      final line = s.substring(start, idx);
      start = idx + 1;
      if (line.isNotEmpty) _onLine(this, line);
      idx = s.indexOf('\n', start);
    }
    if (start > 0) {
      _buf
        ..clear()
        ..write(s.substring(start));
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _socket.destroy();
    } catch (_) {}
    _onClose(this);
  }
}

String _bareJid(String full) {
  final slash = full.indexOf('/');
  return slash < 0 ? full : full.substring(0, slash);
}

String? _bareOf(Object? payload) {
  if (payload == null) return null;
  final s = payload.toString();
  if (s.isEmpty) return null;
  return _bareJid(s);
}
