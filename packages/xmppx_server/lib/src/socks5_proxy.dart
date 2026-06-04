import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'namespaces.dart';

/// XEP-0065 SOCKS5 Bytestreams server-side proxy. Runs an in-process
/// TCP listener that speaks RFC 1928 (no-auth method only) and pairs
/// the initiator/target connections by the dst-addr the XEP defines
/// as `SHA1(SID + initiator-full-JID + target-full-JID)` (lowercase
/// hex, 40 chars).
///
/// Wire-up: pass a `Socks5ProxyService` to `Server(socks5Proxy: …)`.
/// The server then exposes the proxy on the configured subdomain
/// (e.g. `proxy.example.com`) with the XEP-0030 identity
/// `proxy/bytestreams`. Clients perform the standard discovery,
/// streamhost query, activation handshake.
class Socks5ProxyService {
  Socks5ProxyService({
    required this.host,
    required this.externalAddress,
    this.port = 7777,
    this.bindAddress = '0.0.0.0',
  });

  /// JID/domain of this proxy (e.g. `proxy.example.com`). Stanzas to
  /// this address are routed here by the parent server.
  final String host;

  /// Address advertised to remote clients in the streamhost reply.
  final String externalAddress;

  final int port;
  final String bindAddress;

  ServerSocket? _server;

  /// Active port the SOCKS5 listener bound to.
  int get boundPort => _server?.port ?? port;

  /// dst-addr -> connections that completed the SOCKS5 handshake on
  /// that hash but have not been paired yet.
  final Map<String, List<_Conn>> _waiting = <String, List<_Conn>>{};

  /// Start the TCP listener. Idempotent.
  Future<void> listen() async {
    if (_server != null) return;
    _server = await ServerSocket.bind(bindAddress, port);
    _server!.listen(_accept, onError: (_) {});
  }

  Future<void> close() async {
    final s = _server;
    _server = null;
    if (s != null) await s.close();
    for (final list in _waiting.values) {
      for (final c in list) {
        c.destroy();
      }
    }
    _waiting.clear();
  }

  /// XEP-0065 §6.3.2 dst-addr.
  static String dstAddr(String sid, JID initiator, JID target) {
    final bytes =
        utf8.encode('$sid${initiator.toString()}${target.toString()}');
    return sha1.convert(bytes).toString();
  }

  /// IQ dispatch hook called by the parent Server for any stanza
  /// addressed to [host]. Returns true if the stanza was handled.
  bool dispatch(
    Element stanza,
    JID from,
    void Function(JID to, Element stanza) deliver,
  ) {
    if (stanza.name != 'iq') return false;
    final id = stanza.attrs['id'] ?? '';
    final type = stanza.attrs['type'];
    final q = stanza.getChild('query', nsBytestreams);
    if (q == null) return false;

    if (type == 'get') {
      final iq = Element('iq', {
        'type': 'result',
        'from': host,
        'to': from.toString(),
        'id': id,
      });
      final r = iq.c('query', {'xmlns': nsBytestreams});
      r.c('streamhost', {
        'jid': host,
        'host': externalAddress,
        'port': boundPort.toString(),
      });
      deliver(from, iq);
      return true;
    }

    if (type == 'set') {
      final sid = q.attrs['sid'];
      final activate = q.getChild('activate');
      final targetText = activate?.text.trim();
      if (sid == null ||
          sid.isEmpty ||
          targetText == null ||
          targetText.isEmpty) {
        _replyError(deliver, from, id, 'bad-request', 'modify');
        return true;
      }
      final hash = dstAddr(sid, from, parseJid(targetText));
      final list = _waiting[hash];
      if (list == null || list.length < 2) {
        _replyError(deliver, from, id, 'item-not-found', 'cancel');
        return true;
      }
      _pair(hash);
      deliver(from, _result(from, id));
      return true;
    }

    return false;
  }

  Element _result(JID to, String id) => Element('iq', {
        'type': 'result',
        'from': host,
        'to': to.toString(),
        'id': id,
      });

  void _replyError(
    void Function(JID, Element) deliver,
    JID to,
    String id,
    String condition,
    String errType,
  ) {
    final iq = Element('iq', {
      'type': 'error',
      'from': host,
      'to': to.toString(),
      'id': id,
    });
    final err = iq.c('error', {'type': errType});
    err.c(condition, {'xmlns': nsStanzas});
    deliver(to, iq);
  }

  void _accept(Socket sock) {
    try {
      sock.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final conn = _Conn(sock, this);
    conn.start();
  }

  void _registerWaiting(_Conn c) {
    final list = _waiting.putIfAbsent(c.dstAddr!, () => <_Conn>[]);
    list.add(c);
  }

  void _pair(String hash) {
    final list = _waiting.remove(hash);
    if (list == null || list.length < 2) {
      if (list != null) _waiting[hash] = list;
      return;
    }
    final a = list[0];
    final b = list[1];
    for (var i = 2; i < list.length; i++) {
      list[i].destroy();
    }
    a.peer = b;
    b.peer = a;
    a.activate();
    b.activate();
  }
}

/// Per-connection state machine. A single Stream subscription on the
/// underlying [Socket] runs both the SOCKS5 handshake and the post-
/// pairing byte pump, avoiding the "Stream already listened to" trap.
class _Conn {
  _Conn(this.socket, this.service);

  final Socket socket;
  final Socks5ProxyService service;

  /// 0 = greet, 1 = request, 2 = waiting for peer / activation,
  /// 3 = paired (forwarding).
  int state = 0;

  String? dstAddr;
  _Conn? peer;
  final BytesBuilder _buf = BytesBuilder(copy: false);

  void start() {
    socket.listen(
      _onData,
      onDone: _onDone,
      onError: (_) => destroy(),
      cancelOnError: true,
    );
  }

  void _onData(Uint8List chunk) {
    if (state == 3) {
      final p = peer;
      if (p == null) {
        destroy();
        return;
      }
      try {
        p.socket.add(chunk);
      } catch (_) {
        destroy();
      }
      return;
    }
    _buf.add(chunk);
    _advance();
  }

  void _onDone() {
    if (state == 3) {
      final p = peer;
      if (p != null) {
        try {
          p.socket.destroy();
        } catch (_) {}
      }
    }
    destroy();
  }

  void destroy() {
    try {
      socket.destroy();
    } catch (_) {}
  }

  void activate() {
    if (peer == null) return;
    state = 3;
    final pending = _buf.takeBytes();
    if (pending.isNotEmpty) {
      try {
        peer!.socket.add(pending);
      } catch (_) {
        destroy();
      }
    }
  }

  void _advance() {
    while (true) {
      if (state == 0) {
        if (_buf.length < 2) return;
        final view = _peek();
        if (view[0] != 0x05) {
          destroy();
          return;
        }
        final n = view[1];
        if (view.length < 2 + n) return;
        _consume(2 + n);
        var ok = false;
        for (var i = 0; i < n; i++) {
          if (view[2 + i] == 0x00) ok = true;
        }
        if (!ok) {
          try {
            socket.add(Uint8List.fromList([0x05, 0xFF]));
          } catch (_) {}
          destroy();
          return;
        }
        try {
          socket.add(Uint8List.fromList([0x05, 0x00]));
        } catch (_) {
          destroy();
          return;
        }
        state = 1;
        continue;
      }
      if (state == 1) {
        if (_buf.length < 5) return;
        final view = _peek();
        if (view[0] != 0x05 || view[1] != 0x01 || view[3] != 0x03) {
          // Only CONNECT + DOMAINNAME per XEP-0065 §6.
          _replySocksError(0x07);
          return;
        }
        final dnLen = view[4];
        final need = 5 + dnLen + 2;
        if (view.length < need) return;
        final dnBytes = view.sublist(5, 5 + dnLen);
        _consume(need);
        final dst = latin1.decode(dnBytes);
        dstAddr = dst;

        // RFC 1928 §6 success reply: echo the DOMAINNAME, port=0.
        final reply = BytesBuilder()
          ..addByte(0x05)
          ..addByte(0x00)
          ..addByte(0x00)
          ..addByte(0x03)
          ..addByte(dnLen)
          ..add(dnBytes)
          ..addByte(0x00)
          ..addByte(0x00);
        try {
          socket.add(reply.toBytes());
        } catch (_) {
          destroy();
          return;
        }
        state = 2;
        service._registerWaiting(this);
        continue;
      }
      // state 2: buffer further bytes; drained on activate().
      return;
    }
  }

  Uint8List _peek() {
    final bytes = _buf.takeBytes();
    _buf.add(bytes); // BytesBuilder has no peek; re-add.
    return bytes;
  }

  void _consume(int n) {
    final bytes = _buf.takeBytes();
    if (n < bytes.length) {
      _buf.add(bytes.sublist(n));
    }
  }

  void _replySocksError(int code) {
    try {
      socket.add(Uint8List.fromList(
          [0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]));
    } catch (_) {}
    destroy();
  }
}
