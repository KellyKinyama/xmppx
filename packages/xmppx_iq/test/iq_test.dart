import 'package:test/test.dart';
import 'package:xmppx_error/xmppx_error.dart';
import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('IqCaller', () {
    test('assigns id and resolves on matching result', () async {
      final sent = <Element>[];
      late Middleware mw;
      mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      final caller = IqCaller(
        middleware: mw,
        send: (e) => mw.handleOutgoing(e),
      );

      final fut = caller.request(
        Element('iq', {'type': 'get'})..c('ping', {'xmlns': 'urn:xmpp:ping'}),
      );

      // wait one microtask for send to flush
      await Future<void>.delayed(Duration.zero);
      expect(sent, hasLength(1));
      final id = sent.first.attrs['id'];
      expect(id, isNotNull);

      // peer replies
      await mw.handleIncoming(Element('iq', {'type': 'result', 'id': id!}));

      final reply = await fut;
      expect(reply.attrs['type'], 'result');
    });

    test('throws StanzaError on error reply', () async {
      late Middleware mw;
      mw = Middleware(send: (e) async {}, onError: (e, st) {});
      final caller = IqCaller(middleware: mw, send: (e) async {});

      final fut = caller.request(
        Element('iq', {'type': 'get', 'id': 'q1'})
          ..c('ping', {'xmlns': 'urn:xmpp:ping'}),
      );

      // Attach the expectation *before* the error reply is dispatched, so
      // the future's error is observed and not flagged as unhandled.
      final exp = expectLater(
        fut,
        throwsA(
          isA<StanzaError>()
              .having((e) => e.condition, 'condition', 'item-not-found')
              .having((e) => e.type, 'type', 'cancel'),
        ),
      );

      await mw.handleIncoming(
        Element('iq', {'type': 'error', 'id': 'q1'})
          ..c('error', {'type': 'cancel'}).c('item-not-found'),
      );

      await exp;
    });

    test('times out without reply', () async {
      late Middleware mw;
      mw = Middleware(send: (e) async {}, onError: (e, st) {});
      final caller = IqCaller(middleware: mw, send: (e) async {});
      await expectLater(
        caller.request(
          Element('iq', {'type': 'get'})..c('x', {'xmlns': 'u'}),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<Object>()),
      );
    });

    test('get() returns the matching child of result', () async {
      late Middleware mw;
      mw = Middleware(send: (e) async {}, onError: (e, st) {});
      late Element captured;
      final caller = IqCaller(middleware: mw, send: (e) async => captured = e);

      final fut = caller.get(
        'peer@s',
        Element('query', {'xmlns': 'jabber:iq:roster'}),
      );

      await Future<void>.delayed(Duration.zero);
      expect(captured.attrs['type'], 'get');
      expect(captured.attrs['to'], 'peer@s');

      await mw.handleIncoming(
        Element('iq', {'type': 'result', 'id': captured.attrs['id']!})
          ..c('query', {'xmlns': 'jabber:iq:roster'}).c('item', {'jid': 'a@b'}),
      );

      final child = await fut;
      expect(child?.name, 'query');
      expect(child?.getChild('item')?.attrs['jid'], 'a@b');
    });
  });

  group('IqCallee', () {
    test('routes get + returns wrapped result', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      IqCallee(middleware: mw).get('urn:xmpp:ping', 'ping', (ctx) {
        return Element('pong', {'xmlns': 'urn:xmpp:ping'});
      });

      await mw.handleIncoming(
        Element('iq', {'type': 'get', 'id': '1', 'from': 'a@b'})
          ..c('ping', {'xmlns': 'urn:xmpp:ping'}),
      );

      expect(sent, hasLength(1));
      expect(sent.first.attrs['type'], 'result');
      expect(sent.first.attrs['to'], 'a@b');
      expect(sent.first.attrs['id'], '1');
      expect(sent.first.getChild('pong')?.attrs['xmlns'], 'urn:xmpp:ping');
    });

    test('handler returning error element wraps as iq error', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      IqCallee(
        middleware: mw,
      ).set('urn:x', 'foo', (ctx) => stanzaErrorElement('modify', 'forbidden'));
      await mw.handleIncoming(
        Element('iq', {'type': 'set', 'id': '7'})..c('foo', {'xmlns': 'urn:x'}),
      );
      expect(sent.single.attrs['type'], 'error');
      expect(sent.single.getChild('error')?.attrs['type'], 'modify');
      expect(sent.single.getChild('error')?.getChild('forbidden'), isNotNull);
    });

    test('no route → service-unavailable', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      IqCallee(middleware: mw);
      await mw.handleIncoming(
        Element('iq', {'type': 'get', 'id': '9'})..c('q', {'xmlns': 'nope'}),
      );
      expect(sent.single.attrs['type'], 'error');
      expect(
        sent.single.getChild('error')?.getChild('service-unavailable'),
        isNotNull,
      );
    });

    test('malformed (no child) → bad-request', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      IqCallee(middleware: mw);
      await mw.handleIncoming(Element('iq', {'type': 'get', 'id': 'x'}));
      expect(sent.single.attrs['type'], 'error');
      expect(sent.single.getChild('error')?.getChild('bad-request'), isNotNull);
    });

    test('handler exception → internal-server-error', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) {},
      );
      IqCallee(
        middleware: mw,
      ).get('urn:y', 'boom', (ctx) => throw Exception('nope'));
      await mw.handleIncoming(
        Element('iq', {'type': 'get', 'id': '1'})
          ..c('boom', {'xmlns': 'urn:y'}),
      );
      expect(sent.single.attrs['type'], 'error');
      expect(
        sent.single.getChild('error')?.getChild('internal-server-error'),
        isNotNull,
      );
    });

    test('result and error iqs pass through (caller territory)', () async {
      final sent = <Element>[];
      final mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => fail('$e'),
      );
      IqCallee(middleware: mw);
      await mw.handleIncoming(Element('iq', {'type': 'result', 'id': '1'}));
      expect(sent, isEmpty);
    });
  });
}
