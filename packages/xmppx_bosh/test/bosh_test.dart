@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:xmppx_bosh/xmppx_bosh.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('BOSH end-to-end', () {
    late Server server;
    late HttpServer http;
    late Uri endpoint;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'p', 'bob': 'p'}),
      );
      // Bind TCP on an ephemeral port so the Server is fully initialised
      // (acceptTransport works without listen(), but keeping symmetry with
      // the WS suite).
      await server.listen(host: '127.0.0.1', port: 0);
      http = await serveBoshXmpp(
        server,
        host: '127.0.0.1',
        port: 0,
        path: '/http-bind',
        wait: const Duration(seconds: 2),
      );
      endpoint = Uri.parse('http://127.0.0.1:${http.port}/http-bind');
    });

    tearDown(() async {
      await http.close(force: true);
      await server.close();
    });

    test('session create returns sid + stream:features with mechanisms',
        () async {
      final client = BoshClient(endpoint);
      final resp = await client.sessionCreate(to: 'example.com');
      expect(resp.localName, 'body');
      expect(resp.attrs['sid'], isNotNull);
      expect(resp.attrs['wait'], '2');
      expect(resp.attrs['hold'], '1');
      final features = resp.getChildren('features');
      // stream:features kept the stream prefix, but body declares xmlns:stream
      // so it's still namespace-correct. Look it up by localName via search.
      final feat = features.isNotEmpty
          ? features.first
          : resp.children.firstWhere(
              (e) => (e as Element).localName == 'features',
            ) as Element;
      final mechs = feat.getChild('mechanisms');
      expect(mechs, isNotNull);
      expect(
        mechs!.getChildren('mechanism').map((m) => m.text).toList(),
        containsAll(['PLAIN']),
      );
      client.close();
    });

    test('PLAIN auth + stream restart + resource binding over BOSH',
        () async {
      final client = BoshClient(endpoint);
      await client.sessionCreate(to: 'example.com');

      // PLAIN auth: \0alice\0p
      final raw = utf8.encode('\u0000alice\u0000p');
      final auth = Element('auth', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-sasl',
        'mechanism': 'PLAIN',
      })..t(base64.encode(raw));
      final authResp = await client.send([auth]);
      final success = authResp.children.firstWhere(
        (e) => (e as Element).localName == 'success',
        orElse: () => throw StateError('no <success>: $authResp'),
      ) as Element;
      expect(success.localName, 'success');

      // Restart the stream to receive the post-auth features.
      final restartResp = await client.send(const [], restart: true);
      final feat2 = restartResp.children.firstWhere(
        (e) => (e as Element).localName == 'features',
      ) as Element;
      expect(feat2.getChild('bind'), isNotNull);

      // Bind a resource.
      final bindIq = Element('iq', {
        'type': 'set',
        'id': 'bind-1',
      })..appendChild(
          Element('bind', {'xmlns': 'urn:ietf:params:xml:ns:xmpp-bind'})
            ..appendChild(Element('resource')..t('boshtest')),
        );
      final bindResp = await client.send([bindIq]);
      final iq = bindResp.children.firstWhere(
        (e) => (e as Element).localName == 'iq',
      ) as Element;
      expect(iq.attrs['type'], 'result');
      final boundJid =
          iq.getChild('bind')?.getChild('jid')?.text;
      expect(boundJid, isNotNull);
      final jid = parseJid(boundJid!);
      expect(jid.local, 'alice');
      expect(jid.domain, 'example.com');
      expect(jid.resource, 'boshtest');

      // Polite terminate.
      await client.send(const [], terminate: true);
      client.close();
    });

    test('unknown sid returns 404 terminate', () async {
      final http2 = HttpClient();
      final req = await http2.postUrl(endpoint);
      req.headers.contentType =
          ContentType.parse('text/xml; charset=utf-8');
      const body =
          '<body xmlns="http://jabber.org/protocol/httpbind" '
          'rid="999" sid="does-not-exist"/>';
      req.write(body);
      final resp = await req.close();
      expect(resp.statusCode, 404);
      final text = await resp.transform(utf8.decoder).join();
      expect(text, contains('type="terminate"'));
      expect(text, contains('item-not-found'));
      http2.close(force: true);
    });
  });
}
