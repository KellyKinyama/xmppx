@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('S2S max-stanza-size DoS guard (RFC 6120 §4.9.3.14)', () {
    late Server srv;
    late S2SManager s2s;
    late int port;

    setUp(() async {
      srv = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      await srv.listen(host: '127.0.0.1', port: 0);
      s2s = S2SManager(
        server: srv,
        secret: 'guarded',
        maxStanzaSize: 1024,
      );
      port = await s2s.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await s2s.close();
      await srv.close();
    });

    test('oversized inbound element triggers <policy-violation/> + close',
        () async {
      final sock = await Socket.connect('127.0.0.1', port);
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
        '<stream:stream xmlns="jabber:server" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'xmlns:db="jabber:server:dialback" '
        'from="b.example" to="a.example" version="1.0">',
      ));
      // Single unterminated element whose body grows past the 1024-char cap.
      sock.add(utf8.encode('<db:result from="b.example" to="a.example">'
          '${'A' * 4096}'));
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
  });
}
