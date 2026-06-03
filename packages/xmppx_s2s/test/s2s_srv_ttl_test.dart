@TestOn('vm')
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_s2s/xmppx_s2s.dart';
import 'package:xmppx_s2s/src/srv_resolver.dart'
    show decodeSrvResponse, encodeSrvQuery;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// SRV resolver that tracks lookup counts and lets the test swap the
/// canned response between calls. Used to verify TTL-driven re-resolve
/// and forget-on-failure re-resolve.
class _CountingResolver implements SrvResolver {
  _CountingResolver(this.records);
  Map<String, List<SrvRecord>> records;
  final Map<String, int> calls = {};

  @override
  Future<List<SrvRecord>> lookup(String name) async {
    calls[name] = (calls[name] ?? 0) + 1;
    return records[name] ?? const [];
  }
}

void main() {
  group('SRV decoder C21 — TTL', () {
    test('decoder surfaces the answer TTL on SrvRecord', () {
      final query = encodeSrvQuery(0x4321, '_xmpp-server._tcp.example.org');
      final qnameLen = query.length - 12 - 4;
      final qname = query.sublist(12, 12 + qnameLen);
      final b = BytesBuilder();
      b.addByte(0x43); b.addByte(0x21);
      b.addByte(0x81); b.addByte(0x80);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00);
      b.addByte(0x00); b.addByte(0x00);
      b.add(qname);
      b.addByte(0x00); b.addByte(0x21);
      b.addByte(0x00); b.addByte(0x01);
      // Answer: pointer to qname, SRV/IN, TTL=600 (0x00000258).
      b.addByte(0xC0); b.addByte(0x0C);
      b.addByte(0x00); b.addByte(0x21);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00); b.addByte(0x02); b.addByte(0x58);
      final target = <int>[]
        ..add(4)
        ..addAll('xmpp'.codeUnits)
        ..add(7)
        ..addAll('example'.codeUnits)
        ..add(3)
        ..addAll('org'.codeUnits)
        ..add(0);
      final rdlength = 6 + target.length;
      b.addByte(0x00); b.addByte(rdlength);
      b.addByte(0x00); b.addByte(0x0A); // priority
      b.addByte(0x00); b.addByte(0x05); // weight
      b.addByte(0x14); b.addByte(0x66); // port 5222
      b.add(target);
      final records =
          decodeSrvResponse(Uint8List.fromList(b.toBytes()), 0x4321);
      expect(records, hasLength(1));
      expect(records.single.ttl, 600);
    });
  });

  group('S2SManager C21 — forgetPeer + TTL', () {
    Future<({S2SManager s2sA, S2SManager s2sB, Server srvA, Server srvB,
        int aS2sPort, int bS2sPort, _CountingResolver resolver})> bootstrap({
      required int ttlSeconds,
    }) async {
      final srvA = Server(
        domain: 'a.example',
        userStore: UserStore.inMemory({'alice': 'p'}),
      );
      final srvB = Server(
        domain: 'b.example',
        userStore: UserStore.inMemory({'bob': 'p'}),
      );
      await srvA.listen(host: '127.0.0.1', port: 0);
      await srvB.listen(host: '127.0.0.1', port: 0);
      final s2sB = S2SManager(server: srvB, secret: 'sb');
      final bS2sPort = await s2sB.listen(host: '127.0.0.1', port: 0);
      final resolver = _CountingResolver({
        '_xmpp-server._tcp.b.example': [
          SrvRecord(
            priority: 10,
            weight: 0,
            port: bS2sPort,
            target: '127.0.0.1',
            ttl: ttlSeconds,
          ),
        ],
      });
      final s2sA = S2SManager(
        server: srvA,
        secret: 'sa',
        srvResolver: resolver,
      );
      final aS2sPort = await s2sA.listen(host: '127.0.0.1', port: 0);
      s2sB.registerPeer(S2SPeer('a.example', '127.0.0.1', aS2sPort));
      return (
        s2sA: s2sA,
        s2sB: s2sB,
        srvA: srvA,
        srvB: srvB,
        aS2sPort: aS2sPort,
        bS2sPort: bS2sPort,
        resolver: resolver,
      );
    }

    Future<void> deliver(Server srvA, Server srvB, String body) async {
      final bob = await Client.tcp(host: '127.0.0.1', port: srvB.port);
      addTearDown(
        () => bob.stop(timeout: const Duration(milliseconds: 500)),
      );
      final got = Completer<Element>();
      bob.connection.events.on('element', (Object? e, [Object? _]) {
        if (e is Element &&
            e.name == 'message' &&
            e.getChild('body')?.text == body &&
            !got.isCompleted) {
          got.complete(e);
        }
      });
      await bob.start(jid: JID('bob', 'b.example'), password: 'p');

      final alice = await Client.tcp(host: '127.0.0.1', port: srvA.port);
      addTearDown(
        () => alice.stop(timeout: const Duration(milliseconds: 500)),
      );
      await alice.start(jid: JID('alice', 'a.example'), password: 'p');
      await alice.send(
        Element('message', {
          'to': 'bob@b.example',
          'type': 'chat',
          'id': 'ttl-${body.hashCode}',
        })..appendChild(Element('body')..t(body)),
      );
      await got.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            throw StateError('bob never got the message: $body'),
      );
    }

    test('forgetPeer evicts cache and re-resolves on next outbound',
        () async {
      final env = await bootstrap(ttlSeconds: 3600);
      addTearDown(() async {
        await env.s2sA.close();
        await env.s2sB.close();
        await env.srvA.close();
        await env.srvB.close();
      });

      await deliver(env.srvA, env.srvB, 'hello-1');
      expect(env.resolver.calls['_xmpp-server._tcp.b.example'], 1);

      // Manually forget. Next send must re-resolve.
      env.s2sA.forgetPeer('b.example');
      await deliver(env.srvA, env.srvB, 'hello-2');
      expect(env.resolver.calls['_xmpp-server._tcp.b.example'], 2);
    });

    test('expired SRV TTL forces re-resolution on next outbound',
        () async {
      // TTL=0 from the resolver means "no expiry tracking" in our
      // implementation, so use 1 second and sleep past it.
      final env = await bootstrap(ttlSeconds: 1);
      addTearDown(() async {
        await env.s2sA.close();
        await env.s2sB.close();
        await env.srvA.close();
        await env.srvB.close();
      });

      await deliver(env.srvA, env.srvB, 'ttl-first');
      expect(env.resolver.calls['_xmpp-server._tcp.b.example'], 1);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      await deliver(env.srvA, env.srvB, 'ttl-second');
      expect(env.resolver.calls['_xmpp-server._tcp.b.example'], 2);
    });
  });
}
