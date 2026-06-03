@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('RFC 6120 §4.9.3.14 max stanza size', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p'}),
        maxStanzaSize: 1024,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('oversized in-flight element triggers <policy-violation/> + close',
        () async {
      final sock = await Socket.connect('127.0.0.1', server.port);
      final buf = StringBuffer();
      final done = Completer<void>();
      sock.cast<List<int>>().transform(utf8.decoder).listen(
            buf.write,
            onDone: () => done.isCompleted ? null : done.complete(),
            onError: (_) => done.isCompleted ? null : done.complete(),
            cancelOnError: false,
          );
      sock.add(utf8.encode(
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="example.com" version="1.0">',
      ));
      // Send a single un-closed <message> whose body grows past the
      // configured 1024-char limit. The server must abort before the
      // parser allocates an arbitrarily large element.
      sock.add(utf8.encode('<message><body>${'A' * 4096}'));
      await done.future.timeout(const Duration(seconds: 3),
          onTimeout: () {});
      try {
        await sock.close();
      } catch (_) {}
      final out = buf.toString();
      expect(out, contains('<stream:error>'));
      expect(out, contains('policy-violation'));
      expect(out, contains('urn:ietf:params:xml:ns:xmpp-streams'));
      expect(out, contains('</stream:stream>'));
    });

    test('benign small stanzas under the limit are unaffected', () async {
      final sock = await Socket.connect('127.0.0.1', server.port);
      final buf = StringBuffer();
      sock.cast<List<int>>().transform(utf8.decoder).listen(buf.write);
      sock.add(utf8.encode(
        '<?xml version="1.0"?>'
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'to="example.com" version="1.0">',
      ));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final out = buf.toString();
      expect(out, isNot(contains('policy-violation')));
      expect(out, contains('<stream:features'));
      try {
        await sock.close();
      } catch (_) {}
    });
  });
}
