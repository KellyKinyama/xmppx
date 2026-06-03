import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

class _Raw {
  _Raw(this.socket, this.sink);

  final Socket socket;
  final StreamController<Element> sink;
  Parser parser = Parser();

  static Future<_Raw> open(int port) async {
    final socket = await Socket.connect('127.0.0.1', port);
    socket.setOption(SocketOption.tcpNoDelay, true);
    final sink = StreamController<Element>.broadcast();
    final raw = _Raw(socket, sink);
    raw.parser.onElement = sink.add;
    raw.parser.onError = (_) {};
    socket
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          (s) => raw.parser.write(s),
          onError: (_) {},
          onDone: sink.close,
        );
    raw._sendHeader();
    return raw;
  }

  void _sendHeader() {
    socket.write(
      "<?xml version='1.0'?>"
      "<stream:stream to='example.com' version='1.0' "
      "xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams'>",
    );
  }

  Future<Element> waitFor(
    bool Function(Element) pred, {
    Duration timeout = const Duration(seconds: 3),
  }) {
    final completer = Completer<Element>();
    late StreamSubscription<Element> sub;
    sub = sink.stream.listen((e) {
      if (!completer.isCompleted && pred(e)) {
        completer.complete(e);
        sub.cancel();
      }
    });
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        sub.cancel();
        throw TimeoutException('no element matched');
      },
    );
  }

  Future<void> saslPlain(String user, String pw) async {
    await waitFor((e) => e.name == 'stream:features');
    final payload = base64.encode(utf8.encode('\u0000$user\u0000$pw'));
    socket.write(
      "<auth xmlns='urn:ietf:params:xml:ns:xmpp-sasl' mechanism='PLAIN'>"
      "$payload</auth>",
    );
    await waitFor((e) => e.name == 'success');
    parser = Parser();
    parser.onElement = sink.add;
    parser.onError = (_) {};
    _sendHeader();
    await waitFor((e) => e.name == 'stream:features');
  }

  Future<void> bind(String resource) async {
    socket.write(
      "<iq type='set' id='bind1'>"
      "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>"
      "<resource>$resource</resource></bind></iq>",
    );
    await waitFor((e) => e.name == 'iq' && e.attrs['id'] == 'bind1');
  }
}

void main() {
  group('xmppx_server XEP-0198 correctness', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('<a h=N/> beyond send-count closes with handled-count-too-high',
        () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      await r.bind('home');
      r.socket.write("<enable xmlns='urn:xmpp:sm:3'/>");
      await r.waitFor((e) => e.name == 'enabled');

      // Server has sent zero stanzas. Acking h=5 is a protocol violation.
      r.socket.write("<a xmlns='urn:xmpp:sm:3' h='5'/>");

      final err = await r.waitFor((e) => e.name == 'stream:error');
      expect(err.getChild('undefined-condition'), isNotNull);
      final app = err.getChild('handled-count-too-high');
      expect(app, isNotNull);
      expect(app!.attrs['h'], '5');
      expect(app.attrs['send-count'], '0');
    });

    test('<failed/> on unknown previd carries h=current_inbound', () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      r.socket.write(
        "<resume xmlns='urn:xmpp:sm:3' previd='ghost' h='0'/>",
      );
      final failed = await r.waitFor((e) => e.name == 'failed');
      expect(failed.attrs['h'], isNotNull);
      expect(int.tryParse(failed.attrs['h']!), isNotNull);
    });
  });
}
