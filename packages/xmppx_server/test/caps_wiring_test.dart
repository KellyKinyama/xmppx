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
    final c = Completer<Element>();
    late StreamSubscription<Element> sub;
    sub = sink.stream.listen((e) {
      if (!c.isCompleted && pred(e)) {
        c.complete(e);
        sub.cancel();
      }
    });
    return c.future.timeout(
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
  group('xmppx_server XEP-0115 caps wiring', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('Server.caps matches entityCapsHash over identity+discoFeatures',
        () {
      final r = entityCapsHash(
        identities: [
          CapsIdentity(category: 'server', type: 'im', name: 'xmppx'),
        ],
        features: server.discoFeatures,
      );
      expect(server.caps.hash, 'sha-1');
      expect(server.caps.ver, r.ver);
      expect(server.caps.node, isNotEmpty);
    });

    test('disco#info with matching caps node echoes node= and lists features',
        () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      await r.bind('home');

      final node = '${server.caps.node}#${server.caps.ver}';
      r.socket.write(
        "<iq type='get' id='d1' to='example.com'>"
        "<query xmlns='http://jabber.org/protocol/disco#info' "
        "node='$node'/></iq>",
      );
      final res = await r.waitFor(
        (e) => e.name == 'iq' && e.attrs['id'] == 'd1',
      );
      expect(res.attrs['type'], 'result');
      final q = res.getChild('query');
      expect(q, isNotNull);
      expect(q!.attrs['node'], node);
      expect(q.getChild('identity'), isNotNull);
      expect(
        q.childElements.where((c) => c.name == 'feature').length,
        greaterThan(0),
      );
    });

    test('disco#info with unknown node returns item-not-found', () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      await r.bind('home');

      r.socket.write(
        "<iq type='get' id='d2' to='example.com'>"
        "<query xmlns='http://jabber.org/protocol/disco#info' "
        "node='https://example.invalid/#bogus'/></iq>",
      );
      final res = await r.waitFor(
        (e) => e.name == 'iq' && e.attrs['id'] == 'd2',
      );
      expect(res.attrs['type'], 'error');
      expect(res.getChild('error')!.getChild('item-not-found'), isNotNull);
    });

    test('disco#info without node still works (no node echoed)', () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      await r.bind('home');

      r.socket.write(
        "<iq type='get' id='d3' to='example.com'>"
        "<query xmlns='http://jabber.org/protocol/disco#info'/></iq>",
      );
      final res = await r.waitFor(
        (e) => e.name == 'iq' && e.attrs['id'] == 'd3',
      );
      expect(res.attrs['type'], 'result');
      expect(res.getChild('query')!.attrs['node'], isNull);
    });
  });
}
