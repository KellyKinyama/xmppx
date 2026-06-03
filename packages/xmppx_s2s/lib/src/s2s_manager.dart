import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'dialback_key.dart';

const String _nsServer = 'jabber:server';
const String _nsStreams = 'http://etherx.jabber.org/streams';
const String _nsDb = 'jabber:server:dialback';

/// A peer the local server knows how to dial out to. In real deployments
/// the host/port come from DNS SRV lookups; this MVP keeps a static map.
class S2SPeer {
  S2SPeer(this.domain, this.host, this.port);
  final String domain;
  final String host;
  final int port;
}

/// Minimal s2s federation manager: spawns a listener for inbound peers,
/// dials out for stanzas addressed to remote domains, and authenticates
/// every connection with single-connection XEP-0220 dialback against a
/// shared `secret`.
///
/// Single-connection means we skip the spec's separate `<db:verify/>`
/// roundtrip on an authoritative-DNS-resolved second socket: both sides
/// already share the secret, so the receiver can validate `<db:result/>`
/// locally. Adequate for in-process tests and trusted private fleets.
class S2SManager {
  S2SManager({
    required this.server,
    required this.secret,
  }) {
    server.remoteRouter = _onOutbound;
  }

  final Server server;
  final String secret;
  String get domain => server.domain;

  final Map<String, S2SPeer> _peers = {};
  final Map<String, _Outgoing> _outgoing = {};
  final Set<_Incoming> _incoming = {};
  ServerSocket? _listener;

  /// Register a known peer endpoint. Required before any local user
  /// sends a stanza to a JID at that peer's domain.
  void registerPeer(S2SPeer peer) {
    _peers[peer.domain] = peer;
  }

  /// Bind the inbound s2s listener. Returns the bound port.
  Future<int> listen({String host = '0.0.0.0', int port = 0}) async {
    final s = await ServerSocket.bind(host, port);
    _listener = s;
    s.listen(_onAccept);
    return s.port;
  }

  Future<void> close() async {
    await _listener?.close();
    _listener = null;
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
    final peer = _peers[remote];
    if (peer == null) {
      _bounceUnreachable(stanza, from);
      return;
    }

    var out = _outgoing[remote];
    if (out == null) {
      out = _Outgoing(
        localDomain: domain,
        remoteDomain: remote,
        peer: peer,
        secret: secret,
      );
      _outgoing[remote] = out;
      out.done.whenComplete(() {
        if (identical(_outgoing[remote], out)) _outgoing.remove(remote);
      });
      out.start();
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
    e.c('remote-server-not-found', {
      'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas',
    });
    try {
      server.routeRemoteInbound(err, parseJid(to));
    } catch (_) {
      server.events.emit('drop', stanza);
    }
  }

  // -- inbound ----------------------------------------------------------

  void _onAccept(Socket socket) {
    final inc = _Incoming(
      localDomain: domain,
      secret: secret,
      socket: socket,
      onStanza: server.routeRemoteInbound,
    );
    _incoming.add(inc);
    inc.done.whenComplete(() => _incoming.remove(inc));
    inc.start();
  }
}

class _Outgoing {
  _Outgoing({
    required this.localDomain,
    required this.remoteDomain,
    required this.peer,
    required this.secret,
  });

  final String localDomain;
  final String remoteDomain;
  final S2SPeer peer;
  final String secret;

  Socket? _socket;
  Parser _parser = Parser();
  String? _streamId;
  bool _authenticated = false;
  final List<Element> _queue = [];
  final Completer<void> _done = Completer<void>();
  Future<void> get done => _done.future;

  void start() {
    () async {
      try {
        final s = await Socket.connect(peer.host, peer.port);
        _socket = s;
        _parser.onStart = _onStart;
        _parser.onElement = _onElement;
        _parser.onError = (e) {};
        s.listen(
          (b) {
            try {
              _parser.write(utf8.decode(b));
            } catch (_) {}
          },
          onDone: _markDone,
          onError: (_) => _markDone(),
          cancelOnError: false,
        );
        final hdr = '<?xml version="1.0"?><stream:stream '
            'xmlns="$_nsServer" xmlns:stream="$_nsStreams" '
            'xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain" '
            'version="1.0">';
        s.add(utf8.encode(hdr));
      } catch (_) {
        _markDone();
      }
    }();
  }

  void _onStart(Element root) {
    _streamId = root.attrs['id'];
    final key = dialbackKey(secret, localDomain, remoteDomain, _streamId ?? '');
    final dbResult =
        '<db:result xmlns:db="$_nsDb" from="$localDomain" to="$remoteDomain">'
        '$key</db:result>';
    _socket?.add(utf8.encode(dbResult));
  }

  void _onElement(Element el) {
    if (el.localName == 'result' && el.getNS() == _nsDb) {
      if (el.attrs['type'] == 'valid') {
        _authenticated = true;
        for (final stanza in _queue) {
          _writeStanza(stanza);
        }
        _queue.clear();
      } else {
        _markDone();
      }
    }
    // We ignore peer→us stanzas on the outbound socket per XEP-0220
    // (incoming traffic is on the peer's own outbound connection to us).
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
    await _socket?.close();
    _markDone();
  }

  void _markDone() {
    if (!_done.isCompleted) _done.complete();
  }
}

class _Incoming {
  _Incoming({
    required this.localDomain,
    required this.secret,
    required this.socket,
    required this.onStanza,
  });

  final String localDomain;
  final String secret;
  final Socket socket;
  final void Function(Element stanza, JID from) onStanza;

  final Parser _parser = Parser();
  late final String _streamId;
  String? _authenticatedAs;
  final Completer<void> _done = Completer<void>();
  Future<void> get done => _done.future;

  void start() {
    _streamId = 's2s-${DateTime.now().microsecondsSinceEpoch}';
    _parser.onStart = _onStart;
    _parser.onElement = _onElement;
    _parser.onError = (e) {};
    socket.listen(
      (b) {
        try {
          _parser.write(utf8.decode(b));
        } catch (_) {}
      },
      onDone: _markDone,
      onError: (_) => _markDone(),
      cancelOnError: false,
    );
  }

  void _onStart(Element root) {
    final from = root.attrs['from'] ?? '';
    final hdr = '<?xml version="1.0"?><stream:stream '
        'xmlns="$_nsServer" xmlns:stream="$_nsStreams" '
        'xmlns:db="$_nsDb" from="$localDomain" to="$from" '
        'id="$_streamId" version="1.0">';
    socket.add(utf8.encode(hdr));
  }

  void _onElement(Element el) {
    if (el.localName == 'result' && el.getNS() == _nsDb) {
      final from = el.attrs['from'];
      final to = el.attrs['to'];
      final key = el.text;
      if (from == null || to == null || key.isEmpty) {
        _reject();
        return;
      }
      final expected = dialbackKey(secret, from, to, _streamId);
      if (key == expected) {
        _authenticatedAs = from;
        socket.add(utf8.encode(
          '<db:result xmlns:db="$_nsDb" from="$to" to="$from" '
          'type="valid"/>',
        ));
      } else {
        socket.add(utf8.encode(
          '<db:result xmlns:db="$_nsDb" from="$to" to="$from" '
          'type="invalid"/>',
        ));
        _reject();
      }
      return;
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

  void _reject() {
    () async {
      try {
        socket.add(utf8.encode('</stream:stream>'));
      } catch (_) {}
      await socket.close();
      _markDone();
    }();
  }

  Future<void> close() async {
    try {
      socket.add(utf8.encode('</stream:stream>'));
    } catch (_) {}
    await socket.close();
    _markDone();
  }

  void _markDone() {
    if (!_done.isCompleted) _done.complete();
  }
}
