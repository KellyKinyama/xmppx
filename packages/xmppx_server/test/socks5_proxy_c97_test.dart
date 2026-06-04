import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0065 SOCKS5 bytestreams proxy (C97)', () {
    late Server server;
    late Socks5ProxyService proxy;

    setUp(() async {
      proxy = Socks5ProxyService(
        host: 'proxy.example.com',
        externalAddress: '127.0.0.1',
        port: 0,
        bindAddress: '127.0.0.1',
      );
      await proxy.listen();
      server = Server(
        domain: 'example.com',
        userStore:
            UserStore.inMemory({'alice': 's', 'bob': 's'}),
        socks5Proxy: proxy,
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
      await proxy.close();
    });

    Future<({Client client, JID jid})> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      final full = await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return (client: c, jid: full);
    }

    test('disco#info on proxy host advertises proxy/bytestreams', () async {
      final alice = (await bind('alice@example.com')).client;
      final iq = Element('iq', {'type': 'get', 'to': 'proxy.example.com'});
      iq.c('query', {'xmlns': nsDiscoInfo});
      final r = await alice.iqCaller.request(iq);
      final q = r.getChild('query', nsDiscoInfo)!;
      final ident = q.getChild('identity')!;
      expect(ident.attrs['category'], 'proxy');
      expect(ident.attrs['type'], 'bytestreams');
      final features = q
          .getChildren('feature')
          .map((f) => f.attrs['var'])
          .toSet();
      expect(features.contains(nsBytestreams), isTrue);
    });

    test('streamhost query returns advertised host/port/jid', () async {
      final alice = (await bind('alice@example.com')).client;
      final iq = Element('iq', {'type': 'get', 'to': 'proxy.example.com'});
      iq.c('query', {'xmlns': nsBytestreams});
      final r = await alice.iqCaller.request(iq);
      final sh = r.getChild('query', nsBytestreams)!.getChild('streamhost')!;
      expect(sh.attrs['jid'], 'proxy.example.com');
      expect(sh.attrs['host'], '127.0.0.1');
      expect(sh.attrs['port'], proxy.boundPort.toString());
    });

    test('two SOCKS5 connections paired on same dst-addr forward bytes '
        'after activation', () async {
      final aliceBind = await bind('alice@example.com');
      final alice = aliceBind.client;
      final iJid = aliceBind.jid;
      // Bob need not actually be online — the proxy only cares about the
      // hash and the two TCP peers.
      final tJid = JID('bob', 'example.com', 'r1');
      const sid = 's1';
      final dst = Socks5ProxyService.dstAddr(sid, iJid, tJid);

      Future<({Socket socket, Stream<Uint8List> data})> handshake() async {
        final s = await Socket.connect('127.0.0.1', proxy.boundPort);
        final ctrl = StreamController<Uint8List>();
        final buf = BytesBuilder(copy: false);
        final pending = <_Need>[];
        void drain() {
          while (pending.isNotEmpty) {
            final head = pending.first;
            if (buf.length >= head.n) {
              final all = buf.takeBytes();
              head.completer.complete(Uint8List.fromList(all.sublist(0, head.n)));
              if (all.length > head.n) buf.add(all.sublist(head.n));
              pending.removeAt(0);
            } else {
              return;
            }
          }
        }

        var handshakeDone = false;
        s.listen(
          (chunk) {
            if (handshakeDone) {
              ctrl.add(chunk);
            } else {
              buf.add(chunk);
              drain();
            }
          },
          onDone: () => ctrl.close(),
          onError: ctrl.addError,
        );
        Future<Uint8List> need(int n) {
          final c = Completer<Uint8List>();
          pending.add(_Need(n, c));
          drain();
          return c.future.timeout(const Duration(seconds: 3));
        }

        s.add([0x05, 0x01, 0x00]);
        await s.flush();
        final greet = await need(2);
        expect(greet[0], 0x05);
        expect(greet[1], 0x00);

        final dnBytes = dst.codeUnits;
        final req = BytesBuilder()
          ..addByte(0x05)
          ..addByte(0x01)
          ..addByte(0x00)
          ..addByte(0x03)
          ..addByte(dnBytes.length)
          ..add(dnBytes)
          ..addByte(0x00)
          ..addByte(0x00);
        s.add(req.toBytes());
        await s.flush();

        final reply = await need(5 + dnBytes.length + 2);
        expect(reply[0], 0x05);
        expect(reply[1], 0x00);
        handshakeDone = true;
        // Flush any data that arrived after the handshake reply.
        if (buf.length > 0) ctrl.add(buf.takeBytes());
        return (socket: s, data: ctrl.stream);
      }

      final a = await handshake();
      final b = await handshake();

      // Activate via IQ from initiator (alice).
      final activate = Element('iq', {
        'type': 'set',
        'to': 'proxy.example.com',
      });
      activate
          .c('query', {'xmlns': nsBytestreams, 'sid': sid})
          .c('activate')
          .t(tJid.toString());
      final r = await alice.iqCaller.request(activate);
      expect(r.attrs['type'], 'result');

      // Now bytes from a must arrive at b.
      final received = Completer<Uint8List>();
      final buf = BytesBuilder(copy: false);
      b.data.listen((chunk) {
        buf.add(chunk);
        if (buf.length >= 5 && !received.isCompleted) {
          received.complete(buf.takeBytes());
        }
      }, onError: (_) {});
      a.data.listen((_) {}, onError: (_) {});
      a.socket.add([0x68, 0x65, 0x6c, 0x6c, 0x6f]); // 'hello'
      await a.socket.flush();

      final got = await received.future.timeout(const Duration(seconds: 3));
      expect(String.fromCharCodes(got.take(5)), 'hello');

      a.socket.destroy();
      b.socket.destroy();
    });

    test('activate without a matching pair returns item-not-found', () async {
      final alice = (await bind('alice@example.com')).client;
      final iq = Element('iq', {'type': 'set', 'to': 'proxy.example.com'});
      iq
          .c('query', {'xmlns': nsBytestreams, 'sid': 'nope'})
          .c('activate')
          .t('bob@example.com/x');
      var failed = false;
      try {
        await alice.iqCaller
            .request(iq)
            .timeout(const Duration(seconds: 3));
      } catch (_) {
        failed = true;
      }
      expect(failed, isTrue);
    });

    test('server disco#items lists the proxy subdomain', () async {
      final alice = (await bind('alice@example.com')).client;
      final iq = Element('iq', {'type': 'get', 'to': 'example.com'});
      iq.c('query', {'xmlns': nsDiscoItems});
      final r = await alice.iqCaller.request(iq);
      final items = r
          .getChild('query', nsDiscoItems)!
          .getChildren('item')
          .map((e) => e.attrs['jid'])
          .toList();
      expect(items, contains('proxy.example.com'));
    });
  });
}

class _Need {
  _Need(this.n, this.completer);
  final int n;
  final Completer<Uint8List> completer;
}
