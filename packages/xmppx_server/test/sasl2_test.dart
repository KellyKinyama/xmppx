import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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

/// HT-SHA-256-NONE initial-response per draft-schmaus-kitten-sasl-ht:
/// `username || 0x00 || HMAC-SHA-256(token, "Initiator")`.
String _fastIR(String user, String token) {
  final sig = Hmac(sha256, utf8.encode(token)).convert(utf8.encode('Initiator')).bytes;
  final userBytes = utf8.encode(user);
  final out = Uint8List(userBytes.length + 1 + sig.length)
    ..setRange(0, userBytes.length, userBytes)
    ..[userBytes.length] = 0
    ..setRange(userBytes.length + 1, userBytes.length + 1 + sig.length, sig);
  return base64.encode(out);
}

/// Expected `<additional-data/>` payload: HMAC-SHA-256(token, "Responder").
String _expectedResponder(String token) => base64.encode(
      Hmac(sha256, utf8.encode(token)).convert(utf8.encode('Responder')).bytes,
    );

void main() {
  group('XEP-0388 SASL2 + XEP-0386 Bind 2 + XEP-0484 FAST', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's3cret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('stream features advertise sasl2 + inline bind2 + fast', () async {
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      final features = await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      final auth = features.getChild('authentication', nsSasl2);
      expect(auth, isNotNull);
      final mechs = auth!.getChildren('mechanism').map((m) => m.text).toList();
      expect(mechs, contains('PLAIN'));
      expect(mechs, contains('HT-SHA-256-NONE'));
      final inline = auth.getChild('inline');
      expect(inline, isNotNull);
      expect(inline!.getChild('bind', nsBind2), isNotNull);
      expect(inline.getChild('fast', nsFast0), isNotNull);
    });

    test(
      'SASL2 PLAIN + inline Bind 2 produces success with authorization-identifier and bound (no restart)',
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
          "<user-agent id='ua-1'><software>xmppx-test</software></user-agent>"
          "<bind xmlns='$nsBind2'><tag>xmppx</tag></bind>"
          "</authenticate>",
        );
        final success = await _waitFor(
          raw.sink,
          (e) => e.name == 'success' && e.attrs['xmlns'] == nsSasl2,
        );
        final authzid = success.getChildText('authorization-identifier');
        expect(authzid, isNotNull);
        expect(authzid, startsWith('alice@example.com/xmppx.'));
        expect(success.getChild('bound', nsBind2), isNotNull);
        expect(success.getChild('token', nsFast0), isNull);

        // We are now online without a stream restart — sending an iq
        // should round-trip via the server's iq pipeline (ping → result).
        raw.socket.write(
          "<iq type='get' id='p1' to='example.com'>"
          "<ping xmlns='urn:xmpp:ping'/></iq>",
        );
        final pong = await _waitFor(
          raw.sink,
          (e) => e.name == 'iq' && e.attrs['id'] == 'p1',
        );
        expect(pong.attrs['type'], 'result');
      },
    );

    test(
      'SASL2 PLAIN with wrong password yields failure not-authorized',
      () async {
        final raw = await _openRaw(server.port, 'example.com');
        addTearDown(() => raw.socket.destroy());
        await _waitFor(
          raw.sink,
          (e) => e.name == 'stream:features' || e.name == 'features',
        );
        raw.socket.write(
          "<authenticate xmlns='$nsSasl2' mechanism='PLAIN'>"
          "<initial-response>${_plainIR('alice', 'wrong')}</initial-response>"
          "</authenticate>",
        );
        final failure = await _waitFor(
          raw.sink,
          (e) => e.name == 'failure' && e.attrs['xmlns'] == nsSasl2,
        );
        expect(failure.getChild('not-authorized'), isNotNull);
      },
    );

    test(
      'request-token on first auth, then HT-SHA-256-NONE auth with that token',
      () async {
        // First auth: request a FAST token.
        final raw1 = await _openRaw(server.port, 'example.com');
        await _waitFor(
          raw1.sink,
          (e) => e.name == 'stream:features' || e.name == 'features',
        );
        raw1.socket.write(
          "<authenticate xmlns='$nsSasl2' mechanism='PLAIN'>"
          "<initial-response>${_plainIR('alice', 's3cret')}</initial-response>"
          "<bind xmlns='$nsBind2'><tag>x</tag></bind>"
          "<request-token xmlns='$nsFast0' mechanism='HT-SHA-256-NONE'/>"
          "</authenticate>",
        );
        final ok1 = await _waitFor(
          raw1.sink,
          (e) => e.name == 'success' && e.attrs['xmlns'] == nsSasl2,
        );
        final tokenEl = ok1.getChild('token', nsFast0);
        expect(tokenEl, isNotNull);
        final token = tokenEl!.attrs['token']!;
        expect(token, isNotEmpty);
        expect(tokenEl.attrs['expiry'], isNotNull);
        raw1.socket.destroy();

        // Second auth: present the token via HT-SHA-256-NONE.
        final raw2 = await _openRaw(server.port, 'example.com');
        addTearDown(() => raw2.socket.destroy());
        await _waitFor(
          raw2.sink,
          (e) => e.name == 'stream:features' || e.name == 'features',
        );
        raw2.socket.write(
          "<authenticate xmlns='$nsSasl2' mechanism='HT-SHA-256-NONE'>"
          "<initial-response>${_fastIR('alice', token)}</initial-response>"
          "<bind xmlns='$nsBind2'><tag>x</tag></bind>"
          "</authenticate>",
        );
        final ok2 = await _waitFor(
          raw2.sink,
          (e) => e.name == 'success' && e.attrs['xmlns'] == nsSasl2,
        );
        expect(
          ok2.getChildText('authorization-identifier'),
          startsWith('alice@example.com/x.'),
        );
        expect(ok2.getChildText('additional-data'), _expectedResponder(token));
      },
    );

    test('HT-SHA-256-NONE with bad token fails not-authorized', () async {
      final raw = await _openRaw(server.port, 'example.com');
      addTearDown(() => raw.socket.destroy());
      await _waitFor(
        raw.sink,
        (e) => e.name == 'stream:features' || e.name == 'features',
      );
      raw.socket.write(
        "<authenticate xmlns='$nsSasl2' mechanism='HT-SHA-256-NONE'>"
        "<initial-response>${_fastIR('alice', 'nope')}</initial-response>"
        "</authenticate>",
      );
      final failure = await _waitFor(
        raw.sink,
        (e) => e.name == 'failure' && e.attrs['xmlns'] == nsSasl2,
      );
      expect(failure.getChild('not-authorized'), isNotNull);
    });
  });
}
