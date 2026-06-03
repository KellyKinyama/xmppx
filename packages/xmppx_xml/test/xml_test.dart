import 'package:test/test.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('Element', () {
    test('build and serialise', () {
      final e = Element('message', {'to': 'a@b', 'type': 'chat'})
        ..c('body').t('hi <there>');
      expect(
        e.toString(),
        '<message to="a@b" type="chat"><body>hi &lt;there&gt;</body></message>',
      );
    });

    test('getChild / getChildText / namespace', () {
      final root = Element('iq', {'xmlns': 'jabber:client'});
      root.c('query', {'xmlns': 'jabber:iq:roster'}).c('item').t('x');
      expect(root.getChild('query', 'jabber:iq:roster'), isNotNull);
      expect(root.getChild('query', 'wrong'), isNull);
      expect(root.getChild('query')!.getChild('item')!.text, 'x');
    });

    test('self-closing serialisation', () {
      expect(Element('br').toString(), '<br/>');
    });

    test('attribute escaping', () {
      final e = Element('a', {'x': '"&<>'});
      expect(e.toString(), '<a x="&quot;&amp;&lt;&gt;"/>');
    });

    test('prefix / localName / namespace lookup via xmlns:prefix', () {
      final root = Element('stream:stream', {
        'xmlns': 'jabber:client',
        'xmlns:stream': 'http://etherx.jabber.org/streams',
      });
      final err = Element('stream:error')..parent = root;
      expect(err.prefix, 'stream');
      expect(err.localName, 'error');
      expect(err.getNS(), 'http://etherx.jabber.org/streams');
      expect(err.isA('error', 'http://etherx.jabber.org/streams'), isTrue);
      expect(err.isA('error', 'urn:wrong'), isFalse);
      expect(err.isA('error'), isTrue); // no-ns check
    });
  });

  group('Parser', () {
    Parser mk({
      void Function(Element)? onStart,
      void Function(Element)? onEl,
      void Function()? onEnd,
      void Function(XmlError)? onErr,
    }) {
      return Parser()
        ..onStart = onStart
        ..onElement = onEl
        ..onEnd = onEnd
        ..onError = onErr;
    }

    test('emits stream open + stanza + close', () {
      Element? root;
      final stanzas = <Element>[];
      var ended = false;
      final p = mk(
        onStart: (r) => root = r,
        onEl: stanzas.add,
        onEnd: () => ended = true,
      );
      p.write(
        "<?xml version='1.0'?><stream:stream from='c@x' to='x' xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams'>",
      );
      expect(root, isNotNull);
      expect(root!.name, 'stream:stream');
      expect(root!.attrs['from'], 'c@x');
      expect(stanzas, isEmpty);

      p.write('<message to="b@x"><body>hi</body></message>');
      expect(stanzas, hasLength(1));
      expect(stanzas[0].name, 'message');
      expect(stanzas[0].getChildText('body'), 'hi');

      p.write('</stream:stream>');
      expect(ended, isTrue);
    });

    test('handles chunked input across token boundaries', () {
      final stanzas = <Element>[];
      final p = mk(onStart: (_) {}, onEl: stanzas.add);
      const doc =
          "<s xmlns='n'><iq id='1' type='get'><ping xmlns='urn:xmpp:ping'/></iq><presence/></s>";
      // feed one char at a time
      for (var i = 0; i < doc.length; i++) {
        p.write(doc[i]);
      }
      expect(stanzas, hasLength(2));
      expect(stanzas[0].name, 'iq');
      expect(stanzas[0].getChild('ping')!.attrs['xmlns'], 'urn:xmpp:ping');
      expect(stanzas[1].name, 'presence');
    });

    test('decodes entities in text and attributes', () {
      final stanzas = <Element>[];
      final p = mk(onStart: (_) {}, onEl: stanzas.add);
      p.write("<s><msg to='a&amp;b'>&lt;hi&gt; &#x41;&#66;</msg></s>");
      expect(stanzas[0].attrs['to'], 'a&b');
      expect(stanzas[0].text, '<hi> AB');
    });

    test('reports mismatched tags', () {
      XmlError? err;
      final p = mk(onStart: (_) {}, onErr: (e) => err = e);
      p.write('<s><a></b></s>');
      expect(err, isNotNull);
    });

    test('self-closing child emits once', () {
      final stanzas = <Element>[];
      final p = mk(onStart: (_) {}, onEl: stanzas.add);
      p.write("<s><presence/></s>");
      expect(stanzas, hasLength(1));
      expect(stanzas[0].name, 'presence');
      expect(stanzas[0].children, isEmpty);
    });

    test(
      'top-level stanzas inherit ns from root but are not in root.children',
      () {
        Element? root;
        final stanzas = <Element>[];
        final p = mk(onStart: (r) => root = r, onEl: stanzas.add);
        p.write(
          "<stream:stream xmlns='jabber:client' "
          "xmlns:stream='http://etherx.jabber.org/streams'>"
          "<stream:error><host-unknown "
          "xmlns='urn:ietf:params:xml:ns:xmpp-streams'/></stream:error>",
        );
        expect(root!.children, isEmpty); // never accumulates
        expect(stanzas, hasLength(1));
        final err = stanzas.first;
        expect(err.name, 'stream:error');
        expect(err.parent, same(root));
        expect(err.getNS(), 'http://etherx.jabber.org/streams');
        expect(err.isA('error', 'http://etherx.jabber.org/streams'), isTrue);
      },
    );
  });
}
