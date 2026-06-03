import 'package:test/test.dart';
import 'package:xmppx_debug/xmppx_debug.dart';
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('hideSensitive', () {
    test('redacts <auth/> SASL payload', () {
      final e = Element('auth', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-sasl',
        'mechanism': 'PLAIN',
      })..t('AGFsaWNlAHNlY3JldA==');
      final r = hideSensitive(e);
      expect(r.toString(), contains('<hidden xmlns="xmppx"/>'));
      expect(r.toString(), isNot(contains('AGFsaWNlAHNlY3JldA==')));
      // original untouched
      expect(e.text, 'AGFsaWNlAHNlY3JldA==');
    });

    test('preserves empty <auth/> with no children', () {
      final e = Element('auth', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-sasl',
        'mechanism': 'EXTERNAL',
      });
      final r = hideSensitive(e);
      expect(identical(r, e), isTrue);
    });

    test('redacts <success/> in SASL ns', () {
      final e = Element('success', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-sasl',
      })..t('payload');
      final r = hideSensitive(e);
      expect(r.toString(), contains('<hidden'));
    });

    test('redacts SASL2 <authenticate/> initial-response only', () {
      final e = Element('authenticate', {
        'xmlns': 'urn:xmpp:sasl:2',
        'mechanism': 'SCRAM-SHA-256',
      });
      e.c('initial-response').t('SECRET-FIRST-FRAME');
      e.c('user-agent', {'id': '123'});
      final r = hideSensitive(e);
      expect(r.toString(), isNot(contains('SECRET-FIRST-FRAME')));
      expect(r.toString(), contains('user-agent'));
    });

    test('SASL2 ns: masks FAST <token/> attr value', () {
      final e = Element('success', {'xmlns': 'urn:xmpp:sasl:2'});
      e.c('token', {'xmlns': 'urn:xmpp:fast:0', 'token': 'real-token-XYZ'});
      final r = hideSensitive(e);
      expect(r.toString(), isNot(contains('real-token-XYZ')));
      expect(r.toString(), contains('hidden by xmppx'));
    });

    test('passes through unrelated elements unchanged', () {
      final e = Element('message', {'to': 'bob@example.com', 'type': 'chat'})
        ..c('body').t('hello');
      final r = hideSensitive(e);
      expect(identical(r, e), isTrue);
      expect(r.toString(), contains('hello'));
    });
  });

  group('installDebug', () {
    test('does nothing when not forced and env unset', () {
      final ev = Emitter();
      final lines = <String>[];
      final teardown = installDebug(ev, log: lines.add);
      ev.emit('element', Element('iq'));
      ev.emit('send', Element('iq'));
      expect(lines, isEmpty);
      teardown();
    });

    test('prints IN/OUT with redaction when forced', () {
      final ev = Emitter();
      final lines = <String>[];
      final teardown = installDebug(ev, force: true, log: lines.add);
      ev.emit(
        'element',
        Element('auth', {
          'xmlns': 'urn:ietf:params:xml:ns:xmpp-sasl',
          'mechanism': 'PLAIN',
        })..t('SECRET'),
      );
      ev.emit('send', Element('iq', {'id': '1'}));
      ev.emit('error', 'boom');
      ev.emit('status', 'online');
      expect(lines.length, 4);
      expect(lines[0], startsWith('IN'));
      expect(lines[0], isNot(contains('SECRET')));
      expect(lines[1], startsWith('OUT'));
      expect(lines[1], contains('iq'));
      expect(lines[2], 'ERROR boom');
      expect(lines[3], startsWith('status online'));
      teardown();
    });

    test('teardown detaches listeners', () {
      final ev = Emitter();
      final lines = <String>[];
      final teardown = installDebug(ev, force: true, log: lines.add);
      teardown();
      ev.emit('element', Element('iq'));
      expect(lines, isEmpty);
    });
  });

  group('cloneElement', () {
    test('deep-copies children and attrs', () {
      final e = Element('m', {'id': '1'})..c('body').t('hi');
      final c = cloneElement(e);
      expect(c.toString(), e.toString());
      // mutations on the clone don't affect the original
      c.attrs['id'] = '2';
      c.getChild('body')!.children.clear();
      expect(e.attrs['id'], '1');
      expect(e.getChildText('body'), 'hi');
    });
  });
}
