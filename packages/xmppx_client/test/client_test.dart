import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_sasl/xmppx_sasl.dart' show nsSasl;
import 'package:xmppx_xml/xmppx_xml.dart';

/// Tiny scripted XMPP server: just enough to walk PLAIN + bind.
class _FakeServer {
  _FakeServer(this._socket) {
    _sub = _socket
        .cast<List<int>>()
        .transform(const Utf8Decoder())
        .listen(
          _buf.write,
          onDone: () {
            if (!_done.isCompleted) _done.complete();
          },
        );
  }

  static Future<_FakeServer> accept(ServerSocket ss) async {
    final s = await ss.first;
    return _FakeServer(s);
  }

  final Socket _socket;
  late final StreamSubscription<String> _sub;
  final StringBuffer _buf = StringBuffer();
  final Completer<void> _done = Completer<void>();

  /// Wait until the running buffer contains [needle], then return the
  /// buffer text. Throws on timeout.
  Future<String> waitFor(
    String needle, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!_buf.toString().contains(needle)) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException(
          'fake server: did not see "$needle" within $timeout. '
          'Saw: ${_buf.toString()}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return _buf.toString();
  }

  void send(String s) => _socket.add(utf8.encode(s));

  Future<void> close() async {
    await _sub.cancel();
    await _socket.close();
  }
}

void main() {
  test('Client.start: open → PLAIN auth → restart → bind → online', () async {
    final ss = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(ss.close);

    // Connect first; resolve the fake server once the client has connected.
    final serverF = _FakeServer.accept(ss);
    final client = await Client.tcp(host: '127.0.0.1', port: ss.port);
    addTearDown(() => client.stop(timeout: const Duration(milliseconds: 500)));
    final server = await serverF;
    addTearDown(server.close);

    final onlineFired = Completer<JID>();
    client.events.on('online', (Object? j, [Object? _]) {
      if (j is JID && !onlineFired.isCompleted) onlineFired.complete(j);
    });

    final startF = client.start(
      jid: parseJid('alice@example.com'),
      password: 'secret',
    );

    // 1. Client opens stream.
    await server.waitFor('<stream:stream');
    server.send(
      "<?xml version='1.0'?>"
      "<stream:stream from='example.com' id='s1' "
      "xmlns='jabber:client' "
      "xmlns:stream='http://etherx.jabber.org/streams' version='1.0'>",
    );

    // 2. Server advertises PLAIN.
    server.send(
      "<stream:features>"
      "<mechanisms xmlns='$nsSasl'>"
      "<mechanism>PLAIN</mechanism>"
      "</mechanisms>"
      "</stream:features>",
    );

    // 3. Wait for <auth> and verify PLAIN payload.
    final afterAuth = await server.waitFor('</auth>');
    final authStart = afterAuth.indexOf('<auth');
    final authEnd = afterAuth.indexOf('</auth>') + '</auth>'.length;
    final authXml = afterAuth.substring(authStart, authEnd);
    expect(authXml, contains("mechanism=\"PLAIN\""));
    // base64 of '\u0000alice\u0000secret'
    expect(authXml, contains('AGFsaWNlAHNlY3JldA=='));

    // 4. <success/> then expect a stream restart.
    server.send("<success xmlns='$nsSasl'/>");
    await server.waitFor('<stream:stream', timeout: const Duration(seconds: 3));
    // Yes: there are now TWO occurrences. Let's progress.
    server.send(
      "<?xml version='1.0'?>"
      "<stream:stream from='example.com' id='s2' "
      "xmlns='jabber:client' "
      "xmlns:stream='http://etherx.jabber.org/streams' version='1.0'>",
    );

    // 5. Offer bind.
    server.send(
      "<stream:features>"
      "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'/>"
      "</stream:features>",
    );

    // 6. Wait for iq:set bind, extract id, reply with assigned JID.
    final afterBind = await server.waitFor('</iq>');
    final iqStart = afterBind.lastIndexOf('<iq');
    final iqEnd = afterBind.lastIndexOf('</iq>') + '</iq>'.length;
    final iqXml = afterBind.substring(iqStart, iqEnd);
    expect(iqXml, contains('type="set"'));
    expect(iqXml, contains('<bind'));
    final idMatch = RegExp(r'id="([^"]+)"').firstMatch(iqXml);
    expect(idMatch, isNotNull);
    final id = idMatch!.group(1);

    server.send(
      "<iq type='result' id='$id'>"
      "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>"
      "<jid>alice\u0040example.com/dart-client</jid>"
      "</bind>"
      "</iq>",
    );

    final boundJid = await startF.timeout(const Duration(seconds: 3));
    expect(boundJid.toString(), 'alice@example.com/dart-client');
    expect(client.connection.jid?.toString(), 'alice@example.com/dart-client');
    expect(client.connection.state.name, 'online');

    final eventJid = await onlineFired.future.timeout(
      const Duration(milliseconds: 200),
    );
    expect(eventJid.toString(), 'alice@example.com/dart-client');
  });
}
