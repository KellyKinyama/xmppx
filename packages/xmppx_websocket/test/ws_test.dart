@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_websocket/xmppx_websocket.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('RFC 7395 framing translator', () {
    test('inbound <open xmlns=framing/> becomes <stream:stream>', () {
      final out = WebSocketFramingTransport.translateInboundForTest(
        '<open xmlns="urn:ietf:params:xml:ns:xmpp-framing" '
        'to="example.com" version="1.0"/>',
      );
      expect(out, isNotNull);
      expect(out, contains('<stream:stream'));
      expect(out, contains('xmlns="jabber:client"'));
      expect(out, contains('xmlns:stream="http://etherx.jabber.org/streams"'));
      expect(out, contains('to="example.com"'));
      expect(out, startsWith("<?xml version='1.0'?>"));
    });

    test('inbound <close/> becomes </stream:stream>', () {
      final out = WebSocketFramingTransport.translateInboundForTest(
        '<close xmlns="urn:ietf:params:xml:ns:xmpp-framing"/>',
      );
      expect(out, '</stream:stream>');
    });

    test('inbound stanza passes through verbatim', () {
      const frame =
          '<iq xmlns="jabber:client" type="get" id="1"><ping xmlns="urn:xmpp:ping"/></iq>';
      final out = WebSocketFramingTransport.translateInboundForTest(frame);
      expect(out, frame);
    });

    test('outbound <stream:stream ...> open becomes <open/>', () {
      final out = WebSocketFramingTransport.translateOutboundForTest(
        "<?xml version='1.0'?>"
        '<stream:stream xmlns="jabber:client" '
        'xmlns:stream="http://etherx.jabber.org/streams" '
        'from="example.com" id="abc" version="1.0">',
      );
      expect(out, isNotNull);
      expect(out, contains('<open'));
      expect(out, contains('xmlns="urn:ietf:params:xml:ns:xmpp-framing"'));
      expect(out, contains('from="example.com"'));
      expect(out, contains('id="abc"'));
      expect(out, endsWith('/>'));
    });

    test('outbound </stream:stream> becomes <close/>', () {
      final out = WebSocketFramingTransport.translateOutboundForTest(
        '</stream:stream>',
      );
      expect(out, '<close xmlns="urn:ietf:params:xml:ns:xmpp-framing"/>');
    });

    test('outbound <stream:features> is rewritten with explicit ns', () {
      final out = WebSocketFramingTransport.translateOutboundForTest(
        '<stream:features>'
        '<bind xmlns="urn:ietf:params:xml:ns:xmpp-bind"/>'
        '</stream:features>',
      );
      expect(out, isNotNull);
      expect(out, startsWith('<features'));
      expect(out, contains('xmlns="http://etherx.jabber.org/streams"'));
      expect(out, contains('<bind xmlns="urn:ietf:params:xml:ns:xmpp-bind"'));
      expect(out, endsWith('</features>'));
    });
  });

  group('End-to-end XMPP over WebSocket', () {
    late Server server;
    late HttpServer http;
    late int wsPort;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
      http = await serveWebSocketXmpp(
        server,
        host: '127.0.0.1',
        port: 0,
        path: '/xmpp-websocket',
      );
      wsPort = http.port;
    });

    tearDown(() async {
      await http.close(force: true);
      await server.close();
    });

    test('PLAIN auth + bind over ws://', () async {
      final transport = await connectWebSocketXmpp(
        'ws://127.0.0.1:$wsPort/xmpp-websocket',
      );
      final client = Client(connection: Connection(transport: transport));
      final jid = await client.start(
        jid: JID('alice', 'example.com'),
        password: 'p',
      );
      expect(jid.local, 'alice');
      expect(jid.domain, 'example.com');
      expect(jid.resource, isNotNull);
      await client.stop();
    });

    test('two clients exchange a message over WS', () async {
      final aliceT = await connectWebSocketXmpp(
        'ws://127.0.0.1:$wsPort/xmpp-websocket',
      );
      final alice = Client(connection: Connection(transport: aliceT));
      final aliceJid = await alice.start(
        jid: JID('alice', 'example.com'),
        password: 'p',
      );

      final bobT = await connectWebSocketXmpp(
        'ws://127.0.0.1:$wsPort/xmpp-websocket',
      );
      final bob = Client(connection: Connection(transport: bobT));
      final bobJid = await bob.start(
        jid: JID('bob', 'example.com'),
        password: 'p',
      );

      final got = Completer<Element>();
      bob.connection.events.on('stanza', (Object? e, [Object? _]) {
        if (e is Element && e.name == 'message' && !got.isCompleted) {
          got.complete(e);
        }
      });

      await alice.connection.send(
        Element('message', {
          'to': bobJid.bare().toString(),
          'type': 'chat',
        })..appendChild(Element('body')..t('hello-ws')),
      );

      final msg = await got.future.timeout(const Duration(seconds: 3));
      expect(msg.getChild('body')?.text, 'hello-ws');
      expect(parseJid(msg.attrs['from']!).local, 'alice');

      await alice.stop();
      await bob.stop();
    });
  });
}
