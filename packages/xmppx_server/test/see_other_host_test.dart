@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// One-shot listener that, on the first byte from any client, replies
/// with a stream header + `see-other-host` stream error pointing at
/// [targetHost]:[targetPort], then closes the socket.
class _RedirectListener {
  _RedirectListener._(this._socket, this.targetHost, this.targetPort) {
    _sub = _socket.listen(_onConn, onError: (_) {}, onDone: () {});
  }

  final ServerSocket _socket;
  final String targetHost;
  final int targetPort;
  late final StreamSubscription<Socket> _sub;
  int get port => _socket.port;

  static Future<_RedirectListener> bind({
    required String targetHost,
    required int targetPort,
  }) async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    return _RedirectListener._(s, targetHost, targetPort);
  }

  static Future<_RedirectListener> _bindOn({
    required int bindPort,
    required String targetHost,
    required int targetPort,
  }) async {
    final s = await ServerSocket.bind('127.0.0.1', bindPort);
    return _RedirectListener._(s, targetHost, targetPort);
  }

  void _onConn(Socket sock) {
    var sent = false;
    sock.listen((_) {
      if (sent) return;
      sent = true;
      const ns = 'urn:ietf:params:xml:ns:xmpp-streams';
      sock.write(
        "<?xml version='1.0'?>"
        "<stream:stream xmlns='jabber:client' "
        "xmlns:stream='http://etherx.jabber.org/streams' "
        "from='example.com' id='r1' version='1.0'>"
        '<stream:error>'
        "<see-other-host xmlns='$ns'>$targetHost:$targetPort</see-other-host>"
        '</stream:error>'
        '</stream:stream>',
      );
      sock.flush().then((_) => sock.close()).catchError((_) {});
    }, onError: (_) {}, onDone: () {});
  }

  Future<void> close() async {
    await _sub.cancel();
    try {
      await _socket.close();
    } catch (_) {}
  }
}

StreamError _streamErrorWithAuthority(String authority) {
  const streamsNs = 'urn:ietf:params:xml:ns:xmpp-streams';
  final err = Element('stream:error');
  err.c('see-other-host', {'xmlns': streamsNs}).t(authority);
  return StreamError.fromElement(err);
}

void main() {
  group('see-other-host redirect (C22, RFC 6120 §4.9.3.16)', () {
    test('StreamError.seeOtherHost parses host[:port] / IPv6 forms', () {
      expect(
        _streamErrorWithAuthority('localhost:5222').seeOtherHost,
        equals((host: 'localhost', port: 5222)),
      );
      expect(
        _streamErrorWithAuthority('example.com').seeOtherHost,
        equals((host: 'example.com', port: 5222)),
      );
      expect(
        _streamErrorWithAuthority('[::1]:5223').seeOtherHost,
        equals((host: '::1', port: 5223)),
      );
      expect(
        _streamErrorWithAuthority('[::1]').seeOtherHost,
        equals((host: '::1', port: 5222)),
      );
    });

    test('Client.connectTcp follows a single redirect to the real server',
        () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'correct'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final redirector = await _RedirectListener.bind(
        targetHost: '127.0.0.1',
        targetPort: server.port,
      );
      addTearDown(redirector.close);

      final client = await Client.connectTcp(
        host: '127.0.0.1',
        port: redirector.port,
        jid: parseJid('alice@example.com'),
        password: 'correct',
      ).timeout(const Duration(seconds: 5));
      addTearDown(
        () => client.stop(timeout: const Duration(milliseconds: 500)),
      );
      expect(client.connection.jid?.local, 'alice');
      expect(client.connection.jid?.domain, 'example.com');
    });

    test('Client.connectTcp rethrows when redirect cap is exhausted',
        () async {
      // Self-loop redirector: bind a known port, close it, then re-bind
      // _RedirectListener on the SAME port pointing at itself. Every
      // connect gets redirected back to the same port, forming an
      // infinite loop bounded by maxRedirects.
      final scratch = await ServerSocket.bind('127.0.0.1', 0);
      final selfPort = scratch.port;
      await scratch.close();
      final loop = await _RedirectListener._bindOn(
        bindPort: selfPort,
        targetHost: '127.0.0.1',
        targetPort: selfPort,
      );
      addTearDown(loop.close);

      await expectLater(
        Client.connectTcp(
          host: '127.0.0.1',
          port: loop.port,
          jid: parseJid('alice@example.com'),
          password: 'irrelevant',
          maxRedirects: 2,
        ).timeout(const Duration(seconds: 5)),
        throwsA(isA<StreamError>().having(
          (e) => e.condition,
          'condition',
          'see-other-host',
        )),
      );
    });

    test('Server with redirectPolicy emits see-other-host stream-error',
        () async {
      final server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'correct'}),
        redirectPolicy: (_) => 'other.example.com:5223',
      );
      await server.listen(host: '127.0.0.1', port: 0);
      addTearDown(server.close);

      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 200)));

      Object? err;
      try {
        await c
            .start(jid: parseJid('alice@example.com'), password: 'correct')
            .timeout(const Duration(seconds: 3));
      } catch (e) {
        err = e;
      }
      expect(err, isA<StreamError>());
      final se = err as StreamError;
      expect(se.condition, 'see-other-host');
      expect(se.seeOtherHost,
          equals((host: 'other.example.com', port: 5223)));
    });

    test('Client.connectTcp follows a Server redirectPolicy to a real server',
        () async {
      // Real server alice/correct.
      final real = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'correct'}),
      );
      await real.listen(host: '127.0.0.1', port: 0);
      addTearDown(real.close);

      // Redirector: a full Server with redirectPolicy pointing at `real`.
      final redirector = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory(const {}),
        redirectPolicy: (_) => '127.0.0.1:${real.port}',
      );
      await redirector.listen(host: '127.0.0.1', port: 0);
      addTearDown(redirector.close);

      final client = await Client.connectTcp(
        host: '127.0.0.1',
        port: redirector.port,
        jid: parseJid('alice@example.com'),
        password: 'correct',
      ).timeout(const Duration(seconds: 5));
      addTearDown(
        () => client.stop(timeout: const Duration(milliseconds: 500)),
      );
      expect(client.connection.jid?.local, 'alice');
    });
  });
}
