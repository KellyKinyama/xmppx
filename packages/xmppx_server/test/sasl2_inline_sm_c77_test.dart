import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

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

String _plainIR(String user, String pass) =>
    base64.encode(utf8.encode('\u0000$user\u0000$pass'));

void main() {
  group('xmppx_server XEP-0388 SASL2 audit (C77)', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's3cret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('inline offer advertises <sm xmlns=urn:xmpp:sm:3/>', () async {
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      final features = await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      final auth = features.getChild('authentication', nsSasl2);
      final inline = auth!.getChild('inline')!;
      expect(inline.getChild('sm', 'urn:xmpp:sm:3'), isNotNull);
    });

    test(
      'SASL2 PLAIN + inline <enable/> embeds <enabled/> in <success/>',
      () async {
        final raw = await _openRaw(server.port, 'example.com');
        addTearDown(() => raw.socket.destroy());
        await _waitFor(
          raw.sink,
          (e) => e.name == 'stream:features' || e.name == 'features',
        );

        raw.socket.write(
          "<authenticate xmlns='$nsSasl2' mechanism='PLAIN'>"
          "<initial-response>${_plainIR('alice', 's3cret')}</initial-response>"
          "<bind xmlns='$nsBind2'/>"
          "<enable xmlns='urn:xmpp:sm:3' resume='true'/>"
          '</authenticate>',
        );

        final success = await _waitFor(raw.sink, (e) => e.name == 'success');
        final enabled = success.getChild('enabled', 'urn:xmpp:sm:3');
        expect(enabled, isNotNull);
        expect(enabled!.attrs['id'], isNotEmpty);
        expect(enabled.attrs['resume'], 'true');
      },
    );

    test('<user-agent> id surfaces via sasl2-user-agent event', () async {
      final received = <Map<String, Object?>>[];
      server.events.on('sasl2-user-agent', (Object? e, [Object? _]) {
        received.add(e as Map<String, Object?>);
      });

      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      raw.socket.write(
        "<authenticate xmlns='$nsSasl2' mechanism='PLAIN'>"
        "<initial-response>${_plainIR('alice', 's3cret')}</initial-response>"
        "<user-agent id='dev-uuid-1'>"
        '<software>xmppx-test</software>'
        '<device>Test Box</device>'
        '</user-agent>'
        "<bind xmlns='$nsBind2'/>"
        '</authenticate>',
      );
      await _waitFor(raw.sink, (e) => e.name == 'success');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(received, hasLength(1));
      expect(received.first['id'], 'dev-uuid-1');
      expect(received.first['software'], 'xmppx-test');
      expect(received.first['device'], 'Test Box');
      expect(received.first['user'], 'alice');
    });
  });
}
