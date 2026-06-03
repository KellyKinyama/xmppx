import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Wait until [predicate] matches some Element parsed from the wire.
/// Returns the matching element.
Future<Element> _waitFor(
  StreamController<Element> sink,
  bool Function(Element) predicate, {
  Duration timeout = const Duration(seconds: 3),
}) {
  final completer = Completer<Element>();
  late StreamSubscription<Element> sub;
  sub = sink.stream.listen((e) {
    if (!completer.isCompleted && predicate(e)) {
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

/// Open a raw XMPP stream over plain TCP and drive a minimal exchange.
Future<({Socket socket, StreamController<Element> sink})> _openRaw(
  int port,
  String domain,
) async {
  final socket = await Socket.connect('127.0.0.1', port);
  socket.setOption(SocketOption.tcpNoDelay, true);
  final parser = Parser();
  final sink = StreamController<Element>.broadcast();
  parser.onElement = sink.add;
  parser.onError = (_) {};
  socket
      .cast<List<int>>()
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen((s) => parser.write(s), onError: (_) {}, onDone: sink.close);
  socket.write(
    "<?xml version='1.0'?>"
    "<stream:stream to='$domain' version='1.0' "
    "xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams'>",
  );
  return (socket: socket, sink: sink);
}

void main() {
  group('xmppx_server XEP-0077 in-band registration', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({}),
        inBandRegistration: true,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('features advertise <register/> when enabled', () async {
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      final features = await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      expect(features.getChild('register', nsRegisterFeature), isNotNull);
    });

    test(
      'iq:get returns username + password form, iq:set creates account',
      () async {
        final raw = await _openRaw(server.port, 'example.com');
        addTearDown(() => raw.socket.destroy());
        await _waitFor(
          raw.sink,
          (e) => e.name == 'stream:features' || e.name == 'features',
        );

        // iq:get
        raw.socket.write(
          "<iq type='get' id='r1'><query xmlns='jabber:iq:register'/></iq>",
        );
        final getReply = await _waitFor(
          raw.sink,
          (e) => e.name == 'iq' && e.attrs['id'] == 'r1',
        );
        final q = getReply.getChild('query', nsRegister)!;
        expect(q.getChild('username'), isNotNull);
        expect(q.getChild('password'), isNotNull);

        // iq:set
        raw.socket.write(
          "<iq type='set' id='r2'>"
          "<query xmlns='jabber:iq:register'>"
          "<username>charlie</username><password>s3cret</password>"
          "</query></iq>",
        );
        final setReply = await _waitFor(
          raw.sink,
          (e) => e.name == 'iq' && e.attrs['id'] == 'r2',
        );
        expect(setReply.attrs['type'], 'result');
        raw.socket.destroy();

        // Now log in with the new credentials via the full client.
        final c = await Client.tcp(host: '127.0.0.1', port: server.port);
        addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
        final jid = await c
            .start(jid: parseJid('charlie@example.com'), password: 's3cret')
            .timeout(const Duration(seconds: 5));
        expect(jid.local, 'charlie');
      },
    );

    test('duplicate registration returns <conflict/>', () async {
      // Pre-seed an account.
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );

      raw.socket.write(
        "<iq type='set' id='ok'><query xmlns='jabber:iq:register'>"
        "<username>dave</username><password>x</password></query></iq>",
      );
      final ok = await _waitFor(
        raw.sink,
        (e) => e.name == 'iq' && e.attrs['id'] == 'ok',
      );
      expect(ok.attrs['type'], 'result');

      raw.socket.write(
        "<iq type='set' id='dup'><query xmlns='jabber:iq:register'>"
        "<username>dave</username><password>y</password></query></iq>",
      );
      final dup = await _waitFor(
        raw.sink,
        (e) => e.name == 'iq' && e.attrs['id'] == 'dup',
      );
      expect(dup.attrs['type'], 'error');
      expect(dup.getChild('error')?.getChild('conflict'), isNotNull);
    });

    test('registration disabled by default: no <register/> feature', () async {
      // Replace server with one where registration is off.
      await server.close();
      server = Server(domain: 'example.com', userStore: UserStore.inMemory({}));
      await server.listen(host: '127.0.0.1', port: 0);
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      final features = await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      expect(features.getChild('register', nsRegisterFeature), isNull);
    });
  });
}
