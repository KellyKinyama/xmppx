@TestOn('vm')
library;

import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_uri/xmppx_uri.dart';

void main() {
  group('parseXmppUri (XEP-0147)', () {
    test('authority + path + query with percent-decoded value', () {
      final u = parseXmppUri(
        'xmpp://guest@example.com/support@example.com/truc?message;'
        'subject=Hello%20World',
      );
      expect(u.authority, parseJid('guest@example.com'));
      expect(u.path, parseJid('support@example.com/truc'));
      expect(u.query?.type, 'message');
      expect(u.query?.params, {'subject': 'Hello World'});
    });

    test('multiple params separated by ;', () {
      final u = parseXmppUri(
        'xmpp:support@example.com/truc?message;subject=Hello%20World;'
        'body=foobar',
      );
      expect(u.authority, isNull);
      expect(u.path, parseJid('support@example.com/truc'));
      expect(u.query?.type, 'message');
      expect(u.query?.params, {'subject': 'Hello World', 'body': 'foobar'});
    });

    test('path only, no query', () {
      final u = parseXmppUri('xmpp:support@example.com/truc');
      expect(u.path, parseJid('support@example.com/truc'));
      expect(u.query, isNull);
    });

    test('query with action only, no params', () {
      final u = parseXmppUri('xmpp:support@example.com?foo');
      expect(u.path, parseJid('support@example.com'));
      expect(u.query?.type, 'foo');
      expect(u.query?.params, isEmpty);
    });

    test('valueless param (flag) decodes to empty string', () {
      final u = parseXmppUri('xmpp:room@chat.example?join;password');
      expect(u.query?.type, 'join');
      expect(u.query?.params, {'password': ''});
    });

    test('rejects input that does not start with xmpp:', () {
      expect(() => parseXmppUri('http://example.com'),
          throwsA(isA<FormatException>()));
    });

    test('xmpp:// without a /path throws', () {
      expect(() => parseXmppUri('xmpp://alice@example.com'),
          throwsA(isA<FormatException>()));
    });
  });
}
