import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_iq/xmppx_iq.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_session_establishment/xmppx_session_establishment.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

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
        Future<void>(() => mw.handleIncoming(iqReply));
      }
    },
    onError: (e, _) => errs.add(e),
  );
  final iq = IqCaller(middleware: mw, send: mw.handleOutgoing);
  return (mw: mw, iq: iq, sent: sent, errs: errs);
}

void main() {
  group('installSessionEstablishment', () {
    test('sends iq:set <session/> when feature is mandatory', () async {
      var serverSawSession = false;
      final h = _harness((payload) {
        if (payload.name == 'session' && payload.attrs['xmlns'] == nsSession) {
          serverSawSession = true;
          return Element('session', {'xmlns': nsSession});
        }
        return null;
      });

      final sf = StreamFeatures(middleware: h.mw);
      installSessionEstablishment(streamFeatures: sf, iqCaller: h.iq);

      final features = Element('features', {'xmlns': nsStream})
        ..c('session', {'xmlns': nsSession});
      await h.mw.handleIncoming(features);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(serverSawSession, isTrue);
      expect(h.errs, isEmpty);
    });

    test('skips when <optional/> is present', () async {
      var serverSaw = false;
      final h = _harness((payload) {
        serverSaw = true;
        return Element('session', {'xmlns': nsSession});
      });

      final sf = StreamFeatures(middleware: h.mw);
      installSessionEstablishment(streamFeatures: sf, iqCaller: h.iq);

      final features = Element('features', {'xmlns': nsStream})
        ..c('session', {'xmlns': nsSession}).c('optional');
      await h.mw.handleIncoming(features);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(serverSaw, isFalse);
      expect(h.sent, isEmpty);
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
