import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0202 entity time', () {
    late Server server;

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 'secret'}),
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() async {
      await server.close();
    });

    test('iq:get returns <utc> and <tzo>', () async {
      final alice = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => alice.stop(timeout: const Duration(milliseconds: 500)));
      await alice
          .start(jid: parseJid('alice@example.com'), password: 'secret')
          .timeout(const Duration(seconds: 5));

      final iq = Element('iq', {'type': 'get', 'to': 'example.com'})
        ..c('time', {'xmlns': nsEntityTime});
      final reply = await alice.iqCaller
          .request(iq)
          .timeout(const Duration(seconds: 3));
      final t = reply.getChild('time', nsEntityTime);
      expect(t, isNotNull);
      final tzo = t!.getChildText('tzo');
      final utc = t.getChildText('utc');
      expect(tzo, matches(RegExp(r'^[+-]\d{2}:\d{2}$')));
      expect(utc, matches(RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')));
      final parsed = DateTime.parse(utc!);
      expect(parsed.isUtc, isTrue);
      expect(
        DateTime.now().toUtc().difference(parsed).inSeconds.abs(),
        lessThan(5),
      );
    });
  });
}
