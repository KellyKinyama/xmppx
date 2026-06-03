import 'package:test/test.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('StreamFeatures.use', () {
    late List<Element> sent;
    late Middleware mw;
    late StreamFeatures sf;
    late List<(Object, StackTrace)> errs;

    setUp(() {
      sent = [];
      errs = [];
      mw = Middleware(
        send: (e) async => sent.add(e),
        onError: (e, st) => errs.add((e, st)),
      );
      sf = StreamFeatures(middleware: mw);
    });

    test('matches advertised feature and calls handler', () async {
      var called = 0;
      sf.use('starttls', 'urn:ietf:params:xml:ns:xmpp-tls', (
        ctx,
        next,
        feature,
      ) async {
        called++;
        expect(feature.name, 'starttls');
        return Element('proceed');
      });

      final features = Element('features', {'xmlns': nsStream})
        ..c('starttls', {'xmlns': 'urn:ietf:params:xml:ns:xmpp-tls'});
      await mw.handleIncoming(features);
      expect(called, 1);
      expect(sent, hasLength(1));
      expect(sent.first.name, 'proceed');
      expect(errs, isEmpty);
    });

    test('ignores non-features stanzas', () async {
      var called = 0;
      sf.use('starttls', 'urn:ietf:params:xml:ns:xmpp-tls', (
        ctx,
        next,
        feature,
      ) async {
        called++;
        return null;
      });

      await mw.handleIncoming(Element('message'));
      expect(called, 0);
    });

    test('skips feature with wrong namespace', () async {
      var called = 0;
      sf.use('mechanisms', 'urn:ietf:params:xml:ns:xmpp-sasl', (
        ctx,
        next,
        feature,
      ) async {
        called++;
        return null;
      });

      final features = Element('features', {'xmlns': nsStream})
        ..c('mechanisms', {'xmlns': 'urn:wrong'});
      await mw.handleIncoming(features);
      expect(called, 0);
    });

    test(
      'falls through to next when registered handler does not match',
      () async {
        var firstCalled = 0;
        var secondCalled = 0;
        sf.use('a', 'urn:a', (ctx, next, feature) async {
          firstCalled++;
          return null;
        });
        sf.use('b', 'urn:b', (ctx, next, feature) async {
          secondCalled++;
          return Element('ok');
        });

        final features = Element('features', {'xmlns': nsStream})
          ..c('b', {'xmlns': 'urn:b'});
        await mw.handleIncoming(features);
        expect(firstCalled, 0);
        expect(secondCalled, 1);
      },
    );
  });
}
