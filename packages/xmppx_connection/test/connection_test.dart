import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Single-subscription sink over a peer transport's incoming bytes.
///
/// LoopbackTransport's `incoming` stream is single-subscription (mirroring a
/// real socket). Tests that need to both observe live progress and collect
/// the full output share one [_PeerSink] instead of `.listen()`-ing twice.
class _PeerSink {
  _PeerSink(Stream<List<int>> bytes) {
    _sub = bytes.transform(const Utf8Decoder()).listen((s) {
      _buf.write(s);
      final list = _waiters.toList();
      for (final w in list) {
        if (!w.completer.isCompleted && _buf.toString().contains(w.needle)) {
          w.completer.complete();
        }
      }
    });
  }

  late final StreamSubscription<String> _sub;
  final StringBuffer _buf = StringBuffer();
  final List<_Waiter> _waiters = [];

  String get text => _buf.toString();

  Future<void> waitFor(String needle, {Duration? timeout}) {
    if (_buf.toString().contains(needle)) return Future.value();
    final c = Completer<void>();
    _waiters.add(_Waiter(needle, c));
    final f = c.future;
    return timeout == null ? f : f.timeout(timeout);
  }

  Future<void> close() => _sub.cancel();
}

class _Waiter {
  _Waiter(this.needle, this.completer);
  final String needle;
  final Completer<void> completer;
}

void main() {
  group('Connection.open', () {
    test(
      'writes header, resolves on peer header, emits open + state',
      () async {
        final (client, server) = LoopbackTransport.pair();
        final c = Connection(transport: client);
        final sink = _PeerSink(server.incoming);

        final states = <ConnState>[];
        c.events.on('status', (s, _) => states.add(s as ConnState));

        final openFuture = c.open(domain: 'example.com', lang: 'en');
        await sink.waitFor(
          '<stream:stream',
          timeout: const Duration(seconds: 2),
        );

        expect(sink.text, contains('xmlns="jabber:client"'));
        expect(sink.text, contains('to="example.com"'));

        await server.add(
          utf8.encode(
            "<?xml version='1.0'?>"
            "<stream:stream from='example.com' id='abc' "
            "xmlns='jabber:client' "
            "xmlns:stream='http://etherx.jabber.org/streams' "
            "version='1.0'>",
          ),
        );

        final root = await openFuture.timeout(const Duration(seconds: 2));
        expect(root.name, 'stream:stream');
        expect(root.attrs['from'], 'example.com');
        expect(c.state, ConnState.open);
        expect(states, containsAll([ConnState.opening, ConnState.open]));

        await sink.close();
        await c.disconnect(timeout: const Duration(milliseconds: 200));
      },
    );
  });

  group('Connection stanza I/O', () {
    test('parses inbound stanzas and emits stanza vs nonza', () async {
      final (client, server) = LoopbackTransport.pair();
      final c = Connection(transport: client);
      final sink = _PeerSink(server.incoming);
      final stanzas = <Element>[];
      final nonzas = <Element>[];
      c.events.on('stanza', (e, _) => stanzas.add(e as Element));
      c.events.on('nonza', (e, _) => nonzas.add(e as Element));

      final openFuture = c.open(domain: 'x');
      await sink.waitFor('<stream:stream');
      await server.add(
        utf8.encode(
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams'>"
          "<features xmlns='http://etherx.jabber.org/streams'/>"
          "<message from='a@x' to='me@x'><body>hi</body></message>",
        ),
      );
      await openFuture.timeout(const Duration(seconds: 2));

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(stanzas, hasLength(1));
      expect(stanzas.first.name, 'message');
      expect(stanzas.first.getChildText('body'), 'hi');
      expect(nonzas, hasLength(1));
      expect(nonzas.first.name, 'features');

      await sink.close();
      await c.disconnect(timeout: const Duration(milliseconds: 200));
    });

    test('send() writes serialised stanza and fires send event', () async {
      final (client, server) = LoopbackTransport.pair();
      final c = Connection(transport: client);
      final sink = _PeerSink(server.incoming);

      final fut = c.open(domain: 'x');
      await sink.waitFor('<stream:stream');
      await server.add(
        utf8.encode(
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams'>",
        ),
      );
      await fut;

      var sentEvent = 0;
      c.events.on('send', (_) => sentEvent++);
      await c.send(Element('presence'));

      await sink.waitFor(
        '<presence',
        timeout: const Duration(milliseconds: 500),
      );
      expect(sink.text, contains('<presence'));
      expect(sentEvent, 1);

      await sink.close();
      await c.disconnect(timeout: const Duration(milliseconds: 200));
    });

    test('stream:error emits error and disconnects', () async {
      final (client, server) = LoopbackTransport.pair();
      final c = Connection(transport: client);
      final sink = _PeerSink(server.incoming);
      Object? err;
      c.events.on('error', (e, _) => err = e);

      final fut = c.open(domain: 'x');
      await sink.waitFor('<stream:stream');
      await server.add(
        utf8.encode(
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams'>"
          "<stream:error><host-unknown "
          "xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error>",
        ),
      );
      await fut;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(err, isA<StreamError>());
      expect((err! as StreamError).condition, 'host-unknown');
      await sink.close();
    });
  });

  group('Connection.disconnect', () {
    test('writes footer and resolves once peer closes the stream', () async {
      final (client, server) = LoopbackTransport.pair();
      final c = Connection(transport: client);
      final sink = _PeerSink(server.incoming);

      final fut = c.open(domain: 'x');
      await sink.waitFor('<stream:stream');
      await server.add(
        utf8.encode(
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams'>",
        ),
      );
      await fut;

      // ignore: unawaited_futures
      sink.waitFor('</stream:stream>').then((_) async {
        await server.add(utf8.encode('</stream:stream>'));
      });

      await c.disconnect(timeout: const Duration(seconds: 1));
      expect(c.state, ConnState.disconnected);
      await sink.close();
    });
  });
}
