import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Minimal raw XMPP test client: drives stream header, SASL PLAIN,
/// restart, bind, and arbitrary nonzas/stanzas.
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

  Future<String> bind(String resource) async {
    socket.write(
      "<iq type='set' id='bind1'>"
      "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>"
      "<resource>$resource</resource></bind></iq>",
    );
    final res = await waitFor(
      (e) => e.name == 'iq' && e.attrs['id'] == 'bind1',
    );
    return res.getChild('bind')!.getChild('jid')!.text;
  }
}

void main() {
  group('xmppx_server XEP-0198 stream management resumption', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret', 'bob': 'hunter2'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('enable resume=true -> drop socket -> resume on new socket', () async {
      final r1 = await _Raw.open(server.port);
      addTearDown(() => r1.socket.destroy());
      await r1.saslPlain('alice', 'secret');
      final jid = await r1.bind('home');
      expect(jid, 'alice@example.com/home');

      r1.socket.write("<enable xmlns='urn:xmpp:sm:3' resume='true'/>");
      final enabled = await r1.waitFor((e) => e.name == 'enabled');
      expect(enabled.attrs['resume'], 'true');
      final smId = enabled.attrs['id']!;

      final session = server.sessions.firstWhere(
        (s) => s.boundJid.toString() == 'alice@example.com/home',
      );
      await session.deliver(
        Element('message', {'from': 'bob@example.com', 'type': 'chat'})
          ..c('body').t('hi there'),
      );
      await r1.waitFor(
        (e) => e.name == 'message' && e.getChildText('body') == 'hi there',
      );
      expect(session.smUnackedCount, 1);

      r1.socket.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(server.sessions.length, 1, reason: 'parked session present');

      final r2 = await _Raw.open(server.port);
      addTearDown(() => r2.socket.destroy());
      await r2.saslPlain('alice', 'secret');
      r2.socket.write("<resume xmlns='urn:xmpp:sm:3' previd='$smId' h='0'/>");
      final resumed = await r2.waitFor((e) => e.name == 'resumed');
      expect(resumed.attrs['previd'], smId);

      final replay = await r2.waitFor(
        (e) => e.name == 'message' && e.getChildText('body') == 'hi there',
      );
      expect(replay.getChildText('body'), 'hi there');
    });

    test('resume with unknown previd -> <failed/>', () async {
      final r = await _Raw.open(server.port);
      addTearDown(() => r.socket.destroy());
      await r.saslPlain('alice', 'secret');
      r.socket.write(
        "<resume xmlns='urn:xmpp:sm:3' previd='no-such-id' h='0'/>",
      );
      final failed = await r.waitFor((e) => e.name == 'failed');
      expect(failed.getChild('item-not-found'), isNotNull);
    });
  });
}
