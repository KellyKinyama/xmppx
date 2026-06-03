import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

void main() {
  group('XEP-0115 entityCapsHash', () {
    test('§5.2 simple generation example', () {
      // Identity: client/pc/Exodus 0.9.1
      // Features: caps, disco#info, disco#items, muc
      // Expected ver = QgayPKawpkPSDYmwT/WM94uAlu0=
      final r = entityCapsHash(
        identities: [
          CapsIdentity(category: 'client', type: 'pc', name: 'Exodus 0.9.1'),
        ],
        features: [
          'http://jabber.org/protocol/caps',
          'http://jabber.org/protocol/disco#info',
          'http://jabber.org/protocol/disco#items',
          'http://jabber.org/protocol/muc',
        ],
      );
      expect(r.hash, 'sha-1');
      expect(r.ver, 'QgayPKawpkPSDYmwT/WM94uAlu0=');
    });

    test('§5.3 complex generation example with extended forms', () {
      // Multi-identity, multi-feature, one extended form (FORM_TYPE
      // urn:xmpp:dataforms:softwareinfo). Expected ver per XEP-0115
      // = q07IKJEyjvHSyhy//CH0CxmKi8w=
      final r = entityCapsHash(
        identities: [
          CapsIdentity(
            category: 'client',
            type: 'pc',
            xmlLang: 'en',
            name: 'Psi 0.11',
          ),
          CapsIdentity(
            category: 'client',
            type: 'pc',
            xmlLang: 'el',
            name: 'Ψ 0.11',
          ),
        ],
        features: [
          'http://jabber.org/protocol/caps',
          'http://jabber.org/protocol/disco#info',
          'http://jabber.org/protocol/disco#items',
          'http://jabber.org/protocol/muc',
        ],
        forms: [
          CapsForm(
            formType: 'urn:xmpp:dataforms:softwareinfo',
            fields: {
              'ip_version': ['ipv4', 'ipv6'],
              'os': ['Mac'],
              'os_version': ['10.5.1'],
              'software': ['Psi'],
              'software_version': ['0.11'],
            },
          ),
        ],
      );
      expect(r.hash, 'sha-1');
      expect(r.ver, 'q07IKJEyjvHSyhy//CH0CxmKi8w=');
    });

    test('feature ordering is canonicalised', () {
      final a = entityCapsHash(
        identities: [CapsIdentity(category: 'server', type: 'im')],
        features: ['b', 'a', 'c'],
      );
      final b = entityCapsHash(
        identities: [CapsIdentity(category: 'server', type: 'im')],
        features: ['c', 'a', 'b'],
      );
      expect(a.ver, b.ver);
    });
  });
}
