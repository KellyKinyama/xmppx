@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:test/test.dart';
import 'package:xmppx_component_core/xmppx_component_core.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Minimal fake component server: accepts ONE connection, performs the
/// XEP-0114 handshake against [expectedSecret], then either holds the
/// stream open or returns a stream error (when [expectedSecret] mismatches
/// what the client sends).
class _FakeComponentServer {
  _FakeComponentServer({required this.expectedSecret, this.streamId = 'sid42'});
  final String expectedSecret;
  final String streamId;
  ServerSocket? _ss;
  Socket? _socket;
  final Completer<bool> _handshakeResult = Completer<bool>();

  int get port => _ss!.port;
  Future<bool> get handshakeAccepted => _handshakeResult.future;

  Future<void> start() async {
    _ss = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _ss!.listen((Socket s) async {
      _socket = s;
      final buf = StringBuffer();
      var sentHeader = false;
      s.listen((bytes) {
        buf.write(utf8.decode(bytes, allowMalformed: true));
        final txt = buf.toString();
        // First step: wait for the component's <stream:stream ... > opening
        // to finish (we don't need to parse it — just respond once we see
        // the closing `>` of the open tag).
        if (!sentHeader && txt.contains('<stream:stream') &&
            txt.indexOf('>', txt.indexOf('<stream:stream')) > 0) {
          sentHeader = true;
          s.add(utf8.encode(
            "<?xml version='1.0'?>"
            "<stream:stream from='muc.example.com' id='$streamId' "
            "xmlns='jabber:component:accept' "
            "xmlns:stream='http://etherx.jabber.org/streams'>",
          ));
        }
        // Second step: look for the <handshake>HEX</handshake> body.
        final hsStart = txt.indexOf('<handshake>');
        final hsEnd = txt.indexOf('</handshake>');
        if (sentHeader && hsStart >= 0 && hsEnd > hsStart) {
          final got = txt.substring(hsStart + '<handshake>'.length, hsEnd);
          final want =
              sha1.convert(utf8.encode('$streamId$expectedSecret')).toString();
          if (got == want) {
            s.add(utf8.encode('<handshake/>'));
            if (!_handshakeResult.isCompleted) _handshakeResult.complete(true);
          } else {
            s.add(utf8.encode(
              '<stream:error><not-authorized '
              "xmlns='urn:ietf:params:xml:ns:xmpp-streams'/>"
              '</stream:error></stream:stream>',
            ));
            if (!_handshakeResult.isCompleted) _handshakeResult.complete(false);
            unawaited(s.close());
          }
          buf.clear(); // avoid re-matching on next chunk
        }
      });
    });
  }

  Future<void> stop() async {
    await _socket?.close();
    await _ss?.close();
  }
}

void main() {
  group('Component XEP-0114 handshake (C30)', () {
    test('valid secret: SHA-1 handshake succeeds, connect() returns',
        () async {
      final fake = _FakeComponentServer(expectedSecret: 's3cr3t');
      await fake.start();
      addTearDown(fake.stop);

      final c = await Component.tcp(
        host: '127.0.0.1',
        port: fake.port,
        domain: 'muc.example.com',
      );
      addTearDown(() => c.disconnect(timeout: const Duration(milliseconds: 200))
          .catchError((_) {}));

      await c.connect(secret: 's3cr3t');
      expect(await fake.handshakeAccepted, isTrue);
    });

    test('wrong secret: server replies <stream:error>, connect() throws',
        () async {
      final fake = _FakeComponentServer(expectedSecret: 'right');
      await fake.start();
      addTearDown(fake.stop);

      final c = await Component.tcp(
        host: '127.0.0.1',
        port: fake.port,
        domain: 'muc.example.com',
      );
      addTearDown(() => c.disconnect(timeout: const Duration(milliseconds: 200))
          .catchError((_) {}));

      await expectLater(c.connect(secret: 'wrong'), throwsA(anything));
      expect(await fake.handshakeAccepted, isFalse);
    });

    test('send() auto-stamps "from" with component domain when missing',
        () async {
      final fake = _FakeComponentServer(expectedSecret: 'k');
      await fake.start();
      addTearDown(fake.stop);

      final c = await Component.tcp(
        host: '127.0.0.1',
        port: fake.port,
        domain: 'muc.example.com',
      );
      addTearDown(() => c.disconnect(timeout: const Duration(milliseconds: 200))
          .catchError((_) {}));

      await c.connect(secret: 'k');

      // Stanza with no from → component fills it in.
      final m1 = Element('message', {'to': 'alice@example.com', 'type': 'chat'})
        ..c('body').t('hi');
      await c.send(m1);
      expect(m1.attrs['from'], 'muc.example.com');

      // Stanza with explicit from → left alone.
      final m2 = Element('message', {
        'from': 'room@muc.example.com/bob',
        'to': 'alice@example.com',
      });
      await c.send(m2);
      expect(m2.attrs['from'], 'room@muc.example.com/bob');
    });
  });
}
