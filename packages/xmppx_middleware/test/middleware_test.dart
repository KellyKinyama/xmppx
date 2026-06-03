import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('compose', () {
    test('runs middleware in order, both halves', () async {
      final log = <String>[];
      final c = compose([
        (ctx, next) async {
          log.add('a-pre');
          final r = await next();
          log.add('a-post');
          return r;
        },
        (ctx, next) async {
          log.add('b-pre');
          final r = await next();
          log.add('b-post');
          return r;
        },
      ]);
      await c(Context(Element('iq')), () async {
        log.add('core');
        return null;
      });
      expect(log, ['a-pre', 'b-pre', 'core', 'b-post', 'a-post']);
    });

    test('non-null reply short-circuits later middleware reply', () async {
      final reply = Element('iq', {'type': 'result'});
      final c = compose([
        (ctx, next) async => reply,
        (ctx, next) async => fail('should not run'),
      ]);
      final got = await c(Context(Element('iq')), () async => null);
      expect(got, same(reply));
    });

    test('double next() throws', () async {
      final c = compose([
        (ctx, next) async {
          await next();
          await next();
          return null;
        },
      ]);
      await expectLater(
        c(Context(Element('iq')), () async => null),
        throwsStateError,
      );
    });

    test('downstream exception propagates', () async {
      final c = compose([
        (ctx, next) async => next(),
        (ctx, next) async => throw Exception('boom'),
      ]);
      await expectLater(
        c(Context(Element('iq')), () async => null),
        throwsException,
      );
    });
  });

  group('Context', () {
    test('defaults message type to normal, presence to available', () {
      expect(Context(Element('message')).type, 'normal');
      expect(Context(Element('presence')).type, 'available');
      expect(Context(Element('iq')).type, '');
      expect(Context(Element('message', {'type': 'chat'})).type, 'chat');
    });

    test('IncomingContext parses from / to with fallbacks', () {
      final ctx = IncomingContext(
        Element('message', {'from': 'a@x/r1'}),
        ourJid: parseJid('me@s/r'),
        ourDomain: 's',
      );
      expect(ctx.from?.toString(), 'a@x/r1');
      // no to attr — falls back to ourJid
      expect(ctx.to?.toString(), 'me@s/r');
      expect(ctx.local, 'a');
      expect(ctx.domain, 'x');
      expect(ctx.resource, 'r1');
    });

    test('OutgoingContext: helpers reflect destination', () {
      final ctx = OutgoingContext(
        Element('message', {'to': 'b@y/r2'}),
        ourJid: parseJid('me@s/r'),
      );
      expect(ctx.from?.toString(), 'me@s/r');
      expect(ctx.to?.toString(), 'b@y/r2');
      expect(ctx.local, 'b');
      expect(ctx.domain, 'y');
      expect(ctx.resource, 'r2');
    });
  });

  group('Middleware', () {
    test('auto-sends short-circuit replies', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('unexpected error: $e'),
      );
      mw.use((ctx, next) async => Element('iq', {'type': 'result'}));
      await mw.handleIncoming(Element('iq', {'type': 'get', 'id': '1'}));
      expect(sent, hasLength(1));
      expect(sent.first.attrs['type'], 'result');
    });

    test('routes errors to onError', () async {
      Object? caught;
      final mw = Middleware(send: (e) async {}, onError: (e, st) => caught = e);
      mw.use((ctx, next) async => throw Exception('bad'));
      await mw.handleIncoming(Element('iq'));
      expect(caught, isA<Exception>());
    });

    test('outgoing filters can rewrite the stanza', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      mw.filter((ctx, next) async {
        ctx.stanza.attrs['x-tag'] = 'on';
        return null;
      });
      await mw.handleOutgoing(Element('message', {'to': 'a@b'}));
      expect(sent.single.attrs['x-tag'], 'on');
    });
  });
}
