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
}
