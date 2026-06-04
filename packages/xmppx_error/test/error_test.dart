import 'package:test/test.dart';
import 'package:xmppx_error/xmppx_error.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  test('fromElement parses condition + text', () {
    final el = Element('error')
      ..c('bad-request', {'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas'})
      ..c('text', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas',
      }).t('no good');
    final err = XmppError.fromElement(el);
    expect(err.condition, 'bad-request');
    expect(err.text, 'no good');
    expect(err.application, isNull);
  });

  test('fromElement captures application-specific element', () {
    final el = Element('error')
      ..c('not-allowed')
      ..c('app-specific', {'xmlns': 'urn:foo'});
    final err = XmppError.fromElement(el);
    expect(err.condition, 'not-allowed');
    expect(err.application?.name, 'app-specific');
  });

  // Ported from @xmpp/error/test.js — text content with surrounding
  // whitespace (e.g. newlines inserted by pretty-printers) must be
  // preserved verbatim, and the application element identity (not just
  // its name) must survive.
  test('fromElement preserves text whitespace and application identity', () {
    final app = Element('escape-your-data', {'xmlns': 'http://example.org/ns'});
    final el = Element('stream:error')
      ..c('some-condition', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-streams',
      })
      ..c('text', {
        'xmlns': 'urn:ietf:params:xml:ns:xmpp-streams',
        'xml:lang': 'langcode',
      }).t('\n        foo\n      ')
      ..appendChild(app);
    final err = XmppError.fromElement(el);
    expect(err.condition, 'some-condition');
    expect(err.text, '\n        foo\n      ');
    expect(identical(err.application, app), isTrue);
  });

  test('empty error defaults to undefined-condition', () {
    final err = XmppError.fromElement(Element('error'));
    expect(err.condition, 'undefined-condition');
  });

  test('StanzaError carries the type attribute', () {
    final el = Element('error', {'type': 'modify'})..c('bad-request');
    final err = StanzaError.fromStanzaError(el);
    expect(err.condition, 'bad-request');
    expect(err.type, 'modify');
    expect(err.toString(), contains('modify'));
  });

  group('builders', () {
    test('streamErrorElement: condition + text in xmpp-streams ns', () {
      final el = streamErrorElement(
        'host-unknown',
        text: 'no such host',
      );
      expect(el.name, 'stream:error');
      final cond = el.childElements.first;
      expect(cond.name, 'host-unknown');
      expect(cond.attrs['xmlns'], nsStreamsError);
      final text = el.getChild('text');
      expect(text, isNotNull);
      expect(text!.text, 'no such host');
      expect(text.attrs['xmlns'], nsStreamsError);
      expect(text.attrs['xml:lang'], 'en');
    });

    test('stanzaErrorReply: swaps from/to, sets type=error, error type', () {
      final iq = Element('iq', {
        'id': 'q1',
        'type': 'get',
        'from': 'alice@example.com/x',
        'to': 'example.com',
      });
      final reply = stanzaErrorReply(
        iq,
        'service-unavailable',
        'cancel',
        text: 'no such feature',
      );
      expect(reply.name, 'iq');
      expect(reply.attrs['type'], 'error');
      expect(reply.attrs['id'], 'q1');
      expect(reply.attrs['from'], 'example.com');
      expect(reply.attrs['to'], 'alice@example.com/x');
      final err = reply.getChild('error');
      expect(err, isNotNull);
      expect(err!.attrs['type'], 'cancel');
      expect(err.getChild('service-unavailable')?.attrs['xmlns'],
          nsStanzasError);
      expect(err.getChild('text')?.text, 'no such feature');
    });

    test('stanzaErrorReply: from override beats original to', () {
      final m = Element('message', {
        'from': 'bob@example.com',
        'to': 'mallory@evil.example',
      });
      final reply = stanzaErrorReply(
        m, 'not-authorized', 'auth',
        from: 'example.com',
      );
      expect(reply.attrs['from'], 'example.com');
      expect(reply.attrs['to'], 'bob@example.com');
    });
  });
}
