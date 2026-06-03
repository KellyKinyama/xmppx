import 'package:test/test.dart';
import 'package:xmppx_jid/xmppx_jid.dart' as xjid;
import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;

void main() {
  group('JID', () {
    test('parses full JID', () {
      final j = parseJid('Alice@Example.COM/Phone');
      expect(j.local, 'alice');
      expect(j.domain, 'example.com');
      expect(j.resource, 'Phone');
      expect(j.toString(), 'alice@example.com/Phone');
    });

    test('domain-only', () {
      final j = parseJid('example.com');
      expect(j.local, isEmpty);
      expect(j.domain, 'example.com');
      expect(j.resource, isEmpty);
    });

    test('bare returns self when no resource', () {
      final j = parseJid('a@b');
      expect(identical(j.bare(), j), isTrue);
    });

    test('bare strips resource', () {
      final j = parseJid('a@b/c');
      final b = j.bare();
      expect(b.resource, isEmpty);
      expect(b.toString(), 'a@b');
    });

    test('equality and hashCode', () {
      expect(parseJid('a@b/c') == parseJid('a@b/c'), isTrue);
      expect(parseJid('a@b/c') == parseJid('a@b/d'), isFalse);
      expect(parseJid('a@b').hashCode, parseJid('a@b').hashCode);
    });

    test('domain required', () {
      expect(() => JID('a', ''), throwsArgumentError);
    });
  });

  group('XEP-0106 escaping', () {
    test('escapes reserved characters', () {
      expect(xjid.escape('jack@server'), r'jack\40server');
      expect(xjid.escape('alice/wonder'), r'alice\2fwonder');
      expect(xjid.escape(r'co\ntrol'), r'co\5cntrol');
    });

    test('round-trips through unescape', () {
      for (final s in [
        'space me',
        'a"b',
        'a&b',
        "a'b",
        'a/b',
        'a:b',
        'a<b>',
        'a@b',
        r'co\de',
      ]) {
        expect(xjid.unescape(xjid.escape(s)), s);
      }
    });

    test('detect ignores already-escaped sequences', () {
      expect(xjid.detect(r'plain\20text'), isFalse);
      expect(xjid.detect('plain text'), isTrue);
      expect(xjid.detect('safe'), isFalse);
    });

    test('JID auto-escapes localpart when needed', () {
      final j = JID('jack@home', 'server');
      expect(j.local, r'jack\40home');
      expect(j.toString(), r'jack\40home@server');
      expect(j.getLocal(unescape: true), 'jack@home');
      expect(j.toString(unescape: true), 'jack@home@server');
    });
  });
}
