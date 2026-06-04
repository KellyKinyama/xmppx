import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_middleware/xmppx_middleware.dart';
import 'package:xmppx_sasl/xmppx_sasl.dart';
import 'package:xmppx_sasl_plain/xmppx_sasl_plain.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

/// In-memory entity used to drive sasl.installSasl without a real
/// transport. Stanzas the host sends end up in [sent]; the test drives the
/// "server" by emitting `'nonza'` events on [events].
class _FakeEntity implements SaslEntity {
  _FakeEntity(this.domain);

  @override
  final String domain;

  @override
  final Emitter events = Emitter();

  final List<Element> sent = [];
  var restarts = 0;

  @override
  Future<void> send(Element stanza) async {
    sent.add(stanza);
  }

  @override
  Future<void> restart() async {
    restarts++;
  }
}

void main() {
  group('SaslFactory', () {
    test('returns null when nothing matches', () {
      final f = SaslFactory();
      expect(f.create(['PLAIN']), isNull);
    });

    test('picks first registered name in offered list', () {
      final f = SaslFactory()
        ..register('PLAIN', PlainMechanism.new)
        ..register('SCRAM-SHA-1', PlainMechanism.new); // placeholder
      final m = f.create(['SCRAM-SHA-1', 'PLAIN'])!;
      expect(m.name, 'PLAIN');
    });
  });

  group('getAvailableMechanisms', () {
    test('intersects offered with registered, dedupes', () {
      final f = SaslFactory()..register('PLAIN', PlainMechanism.new);
      final mechs = Element('mechanisms', {'xmlns': nsSasl})
        ..c('mechanism').t('SCRAM-SHA-1')
        ..c('mechanism').t('PLAIN')
        ..c('mechanism').t('PLAIN');
      expect(getAvailableMechanisms(mechs, f), ['PLAIN']);
    });
  });

  group('PlainMechanism', () {
    test('encodes \\0username\\0password', () {
      final m = PlainMechanism();
      final r = m.response(
        const SaslCredentials(username: 'alice', password: 'sec'),
      );
      expect(r, '\u0000alice\u0000sec');
    });

    test('honours authzid', () {
      final m = PlainMechanism();
      final r = m.response(
        const SaslCredentials(
          username: 'alice',
          password: 'sec',
          authzid: 'admin',
        ),
      );
      expect(r, 'admin\u0000alice\u0000sec');
    });

    test('throws on missing credentials', () {
      final m = PlainMechanism();
      expect(
        () => m.response(const SaslCredentials(username: 'a')),
        throwsArgumentError,
      );
      expect(
        () => m.response(const SaslCredentials(password: 'a')),
        throwsArgumentError,
      );
    });
  });

  group('SaslError.fromElement', () {
    test('parses condition and text', () {
      final el = Element('failure', {'xmlns': nsSasl})
        ..c('not-authorized')
        ..c('text').t('wrong password');
      final err = SaslError.fromElement(el);
      expect(err.condition, 'not-authorized');
      expect(err.text, 'wrong password');
    });
  });

  group('installSasl end-to-end (PLAIN)', () {
    late _FakeEntity entity;
    late Middleware mw;
    late StreamFeatures sf;
    late SaslFactory factory;
    late List<Object> errs;

    setUp(() {
      entity = _FakeEntity('example.com');
      errs = [];
      mw = Middleware(send: entity.send, onError: (e, _) => errs.add(e));
      sf = StreamFeatures(middleware: mw);
      factory = SaslFactory();
      registerPlain(factory);
    });

    test('successful PLAIN: auth → success → restart', () async {
      installSasl(
        streamFeatures: sf,
        saslFactory: factory,
        entity: entity,
        onAuthenticate: (done, mechs, _) async {
          expect(mechs, contains('PLAIN'));
          await done(
            const SaslCredentials(username: 'alice', password: 'sec'),
            'PLAIN',
          );
        },
      );

      // Drive a fake server: when it sees the <auth>, emit <success/>.
      entity.events.on('send', (Object? e, [Object? _]) {
        // ignore: not needed for this test (send already pushed to sent)
      });

      final features = Element('features', {'xmlns': nsStream})
        ..c('mechanisms', {'xmlns': nsSasl}).c('mechanism').t('PLAIN');

      final pending = mw.handleIncoming(features);

      // wait a microtask for the <auth> stanza to land in entity.sent
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(entity.sent, hasLength(1));
      final auth = entity.sent.single;
      expect(auth.name, 'auth');
      expect(auth.attrs['xmlns'], nsSasl);
      expect(auth.attrs['mechanism'], 'PLAIN');
      expect(utf8.decode(base64.decode(auth.text)), '\u0000alice\u0000sec');

      // Server replies <success/>
      entity.events.emit('nonza', Element('success', {'xmlns': nsSasl}));

      await pending;
      expect(entity.restarts, 1);
      expect(errs, isEmpty);
    });

    test('failure: <failure> propagates as SaslError', () async {
      installSasl(
        streamFeatures: sf,
        saslFactory: factory,
        entity: entity,
        onAuthenticate: (done, mechs, _) async {
          await done(
            const SaslCredentials(username: 'a', password: 'b'),
            'PLAIN',
          );
        },
      );

      final features = Element('features', {'xmlns': nsStream})
        ..c('mechanisms', {'xmlns': nsSasl}).c('mechanism').t('PLAIN');
      final pending = mw.handleIncoming(features);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      entity.events.emit(
        'nonza',
        Element('failure', {'xmlns': nsSasl})..c('not-authorized'),
      );

      await pending;
      expect(errs, hasLength(1));
      expect(errs.first, isA<SaslError>());
      expect((errs.first as SaslError).condition, 'not-authorized');
      expect(entity.restarts, 0);
    });

    test('no compatible mechanism throws via middleware onError', () async {
      // factory has PLAIN registered, server only offers EXTERNAL
      installSasl(
        streamFeatures: sf,
        saslFactory: factory,
        entity: entity,
        onAuthenticate: (done, mechs, _) async {
          fail('should not be called');
        },
      );

      final features = Element('features', {'xmlns': nsStream})
        ..c('mechanisms', {'xmlns': nsSasl}).c('mechanism').t('EXTERNAL');

      await mw.handleIncoming(features);
      expect(errs, hasLength(1));
      expect(errs.first, isA<SaslError>());
    });
  });

  // Ported from @xmpp/sasl/test/SASLError.test.js — fromElement must match
  // defined conditions regardless of failure namespace (legacy SASL +
  // SASL2), preserve <text>, and keep any optional-application-specific
  // element by reference.
  group('SaslError.fromElement', () {
    test('legacy SASL namespace', () {
      final el = Element('failure', {'xmlns': nsSasl})
        ..c('aborted', {'xmlns': nsSasl});
      final err = SaslError.fromElement(el);
      expect(err.condition, 'aborted');
      expect(err.text, isNull);
      expect(err.application, isNull);
    });

    test('SASL2 namespace', () {
      final el = Element('failure', {'xmlns': 'urn:xmpp:sasl:2'})
        ..c('aborted', {'xmlns': nsSasl});
      final err = SaslError.fromElement(el);
      expect(err.condition, 'aborted');
    });

    test('preserves <text> and application-specific element identity', () {
      final app = Element('escape-your-data', {
        'xmlns': 'http://example.org/ns',
      });
      final el = Element('failure', {'xmlns': nsSasl})
        ..c('not-authorized', {'xmlns': nsSasl})
        ..c('text', {'xmlns': nsSasl, 'xml:lang': 'en'}).t('go away')
        ..appendChild(app);
      final err = SaslError.fromElement(el);
      expect(err.condition, 'not-authorized');
      expect(err.text, 'go away');
      expect(identical(err.application, app), isTrue);
    });

    test('unknown condition falls back to sasl-failure', () {
      final el = Element('failure', {'xmlns': nsSasl})
        ..c('made-up-thing', {'xmlns': nsSasl});
      final err = SaslError.fromElement(el);
      expect(err.message, 'sasl-failure');
      expect(err.condition, isNull);
      // The unknown child is captured as application data (per ltx/xmpp.js
      // semantics — anything that isn't a known condition or <text> is
      // application-specific).
      expect(err.application?.name, 'made-up-thing');
    });
  });
}
