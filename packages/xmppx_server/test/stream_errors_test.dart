@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

/// Open a raw TCP connection to [host]:[port], send [send] and collect
/// bytes until the socket closes or [timeout] elapses.
Future<String> _rawExchange(
  String host,
  int port,
  String send, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final sock = await Socket.connect(host, port);
  final buf = StringBuffer();
  final done = Completer<void>();
  sock.cast<List<int>>().transform(utf8.decoder).listen(
        buf.write,
        onDone: () => done.isCompleted ? null : done.complete(),
        onError: (_) => done.isCompleted ? null : done.complete(),
        cancelOnError: false,
      );
  sock.add(utf8.encode(send));
  await done.future.timeout(timeout, onTimeout: () {});
  try {
    await sock.close();
  } catch (_) {}
  return buf.toString();
}

void main() {
  group('RFC 6120 §4.9 stream errors', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('host-unknown when client to= attribute mismatches served domain',
        () async {
      final out = await _rawExchange(
        '127.0.0.1',
        server.port,
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="wrong.example" version="1.0">',
      );
      expect(out, contains('<stream:error>'));
      expect(out, contains('host-unknown'));
      expect(out, contains('urn:ietf:params:xml:ns:xmpp-streams'));
      expect(out, contains('</stream:stream>'));
    });

    test('unsupported-version when client advertises version != 1.0',
        () async {
      final out = await _rawExchange(
        '127.0.0.1',
        server.port,
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="example.com" version="0.9">',
      );
      expect(out, contains('unsupported-version'));
      expect(out, contains('urn:ietf:params:xml:ns:xmpp-streams'));
    });

    test('not-well-formed when client sends garbage', () async {
      final out = await _rawExchange(
        '127.0.0.1',
        server.port,
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="example.com" version="1.0">'
        // Mismatched close tag triggers Parser.onError.
        '<message><body>x</wrong>',
      );
      expect(out, contains('not-well-formed'));
      expect(out, contains('urn:ietf:params:xml:ns:xmpp-streams'));
    });

    test('system-shutdown when server.close() is called on live sessions',
        () async {
      // Open a raw header and let the server reply features.
      final sock = await Socket.connect('127.0.0.1', server.port);
      final buf = StringBuffer();
      sock.cast<List<int>>().transform(utf8.decoder).listen(buf.write);
      sock.add(utf8.encode(
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="example.com" version="1.0">',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await server.close();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final out = buf.toString();
      expect(out, contains('system-shutdown'));
      expect(out, contains('urn:ietf:params:xml:ns:xmpp-streams'));
      try {
        await sock.close();
      } catch (_) {}
    });
  });
}
