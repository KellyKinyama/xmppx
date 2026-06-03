import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_connection_tcp/xmppx_connection_tcp.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Same single-subscription sink pattern used in xmppx_connection's tests.
class _PeerSink {
  _PeerSink(Stream<List<int>> bytes) {
    _sub = bytes.cast<List<int>>().transform(const Utf8Decoder()).listen((s) {
      _buf.write(s);
      for (final w in _waiters.toList()) {
        if (!w.completer.isCompleted && _buf.toString().contains(w.needle)) {
          w.completer.complete();
        }
      }
    });
  }
  late final StreamSubscription<String> _sub;
  final StringBuffer _buf = StringBuffer();
  final List<_Waiter> _waiters = [];
  String get text => _buf.toString();
  Future<void> waitFor(String needle, {Duration? timeout}) {
    if (_buf.toString().contains(needle)) return Future.value();
    final c = Completer<void>();
    _waiters.add(_Waiter(needle, c));
    final f = c.future;
    return timeout == null ? f : f.timeout(timeout);
  }

  Future<void> close() => _sub.cancel();
}

class _Waiter {
  _Waiter(this.needle, this.completer);
  final String needle;
  final Completer<void> completer;
}

void main() {
  group('parseTcpUri', () {
    test('extracts host and port', () {
      final u = parseTcpUri('xmpp://chat.example.com:5222')!;
      expect(u.host, 'chat.example.com');
      expect(u.port, 5222);
    });
    test('missing port returns null port', () {
      final u = parseTcpUri('xmpp://example.com')!;
      expect(u.host, 'example.com');
      expect(u.port, isNull);
    });
    test('non-xmpp scheme returns null', () {
      expect(parseTcpUri('ws://example.com'), isNull);
    });
  });

  group('TcpTransport end-to-end', () {
    test(
      'client opens stream against a localhost server and exchanges stanzas',
      () async {
        final server = await ServerSocket.bind('127.0.0.1', 0);
        addTearDown(server.close);

        // Server-side promise of the (single) accepted connection.
        final acceptC = Completer<Socket>();
        final serverSub = server.listen(acceptC.complete);
        addTearDown(serverSub.cancel);

        final client = await TcpTransport.connect('127.0.0.1', server.port);
        addTearDown(client.close);
        final c = Connection(transport: client);

        final accepted = await acceptC.future;
        final serverTransport = TcpTransport.fromSocket(accepted);
        addTearDown(serverTransport.close);
        final sink = _PeerSink(serverTransport.incoming);
        addTearDown(sink.close);

        final stanzas = <Element>[];
        c.events.on('stanza', (e, _) => stanzas.add(e as Element));

        final openF = c.open(domain: '127.0.0.1');
        await sink.waitFor(
          '<stream:stream',
          timeout: const Duration(seconds: 2),
        );
        expect(sink.text, contains('xmlns="jabber:client"'));
        expect(sink.text, contains('to="127.0.0.1"'));

        // server greets back
        serverTransport.add(
          utf8.encode(
            "<?xml version='1.0'?>"
            "<stream:stream from='127.0.0.1' id='abc' "
            "xmlns='jabber:client' "
            "xmlns:stream='http://etherx.jabber.org/streams' version='1.0'>",
          ),
        );
        final root = await openF.timeout(const Duration(seconds: 2));
        expect(root.attrs['from'], '127.0.0.1');
        expect(c.state, ConnState.open);

        // server pushes a message to client
        serverTransport.add(
          utf8.encode("<message from='a@x'><body>hello tcp</body></message>"),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(stanzas, hasLength(1));
        expect(stanzas.first.getChildText('body'), 'hello tcp');

        // client → server
        await c.send(Element('presence'));
        await sink.waitFor('<presence', timeout: const Duration(seconds: 1));

        await c.disconnect(timeout: const Duration(milliseconds: 500));
      },
    );
  });
}
