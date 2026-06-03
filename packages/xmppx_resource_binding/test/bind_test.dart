import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_resource_binding/xmppx_resource_binding.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// Build a (middleware, iqCaller, sentList, errs) harness wired so that
/// outgoing iq:set requests get an auto-generated result injected back
/// through the middleware's incoming chain. [replyFn] receives the
/// outgoing payload and returns the *result payload* (child of the reply
/// iq) — or `null` to skip auto-reply.
({Middleware mw, IqCaller iq, List<Element> sent, List<Object> errs}) _harness(
  Element? Function(Element payload) replyFn,
) {
  final sent = <Element>[];
  final errs = <Object>[];
  late Middleware mw;
  mw = Middleware(
    send: (e) async {
      sent.add(e);
      if (e.name == 'iq' &&
          (e.attrs['type'] == 'set' || e.attrs['type'] == 'get')) {
        final payload = e.childElements.firstOrNull;
        if (payload == null) return;
        final reply = replyFn(payload);
        if (reply == null) return;
        final iqReply = Element('iq', {'type': 'result', 'id': e.attrs['id']!})
          ..appendChild(reply);
        // schedule on next microtask so the caller has stored its Completer.
        Future<void>(() => mw.handleIncoming(iqReply));
      }
    },
    onError: (e, _) => errs.add(e),
  );
  final iq = IqCaller(middleware: mw, send: mw.handleOutgoing);
  return (mw: mw, iq: iq, sent: sent, errs: errs);
}

void main() {
  group('bind', () {
    test('sends iq:set <bind/> and returns assigned JID', () async {
      final h = _harness((payload) {
        expect(payload.name, 'bind');
        expect(payload.attrs['xmlns'], nsBind);
        expect(payload.getChild('resource'), isNull);
        return Element('bind', {'xmlns': nsBind})
          ..c('jid').t('alice@example.com/server-assigned');
      });

      final jid = await bind(iqCaller: h.iq);
      expect(jid.toString(), 'alice@example.com/server-assigned');
      expect(h.sent, hasLength(1));
      expect(h.errs, isEmpty);
    });

    test('forwards client-preferred resource', () async {
      String? sawResource;
      final h = _harness((payload) {
        sawResource = payload.getChildText('resource');
        return Element('bind', {'xmlns': nsBind})
          ..c('jid').t('alice@example.com/laptop');
      });

      final jid = await bind(iqCaller: h.iq, resource: 'laptop');
      expect(sawResource, 'laptop');
      expect(jid.resource, 'laptop');
    });

    test('throws when server response lacks <jid/>', () async {
      final h = _harness((_) => Element('bind', {'xmlns': nsBind}));
      await expectLater(bind(iqCaller: h.iq), throwsA(isA<StateError>()));
    });
  });

  group('installResourceBinding', () {
    test('runs on <bind/> feature and reports JID to onBound', () async {
      final h = _harness(
        (payload) =>
            Element('bind', {'xmlns': nsBind})
              ..c('jid').t('bob@example.com/dart'),
      );

      final sf = StreamFeatures(middleware: h.mw);
      JID? bound;
      installResourceBinding(
        streamFeatures: sf,
        iqCaller: h.iq,
        resource: () async => 'dart',
        onBound: (j) => bound = j,
      );

      final features = Element('features', {'xmlns': nsStream})
        ..c('bind', {'xmlns': nsBind});
      await h.mw.handleIncoming(features);
      // give the iq round-trip a tick
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(bound?.toString(), 'bob@example.com/dart');
      expect(h.errs, isEmpty);
    });
  });
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull {
    final it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
