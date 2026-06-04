import 'dart:async';

import 'package:test/test.dart';
import 'package:xmppx_client/xmppx_client.dart';
import 'package:xmppx_jid/xmppx_jid.dart' show parseJid;
import 'package:xmppx_server/xmppx_server.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

void main() {
  group('xmppx_server XEP-0337 event logging (C96)', () {
    late Server server;

    Future<Client> bind(String jid) async {
      final c = await Client.tcp(host: '127.0.0.1', port: server.port);
      addTearDown(() => c.stop(timeout: const Duration(milliseconds: 500)));
      await c
          .start(jid: parseJid(jid), password: 's')
          .timeout(const Duration(seconds: 5));
      return c;
    }

    setUp(() async {
      server = Server(
        domain: 'example.com',
        userStore: UserStore.inMemory({'alice': 's', 'bob': 's'}),
        admins: {'alice@example.com'},
      );
      await server.listen(host: '127.0.0.1', port: 0);
    });

    tearDown(() => server.close());

    test('logEvent delivers a headline message with <log/> to admin sessions',
        () async {
      final alice = await bind('alice@example.com');
      final got = Completer<Element>();
      alice.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.getChild('log', nsEventLog) != null &&
            !got.isCompleted) {
          got.complete(raw);
        }
      });

      final n = server.logEvent(EventLog(
        id: 'evt-1',
        timestamp: DateTime.utc(2026, 6, 4, 12, 0, 0),
        type: 'security',
        level: 'warning',
        facility: 'auth',
        message: 'failed login from 10.0.0.1',
        tags: const {'ip': '10.0.0.1'},
      ));
      expect(n, 1);

      final msg = await got.future.timeout(const Duration(seconds: 3));
      expect(msg.attrs['type'], 'headline');
      expect(msg.attrs['from'], 'example.com');
      final log = msg.getChild('log', nsEventLog)!;
      expect(log.attrs['id'], 'evt-1');
      expect(log.attrs['timestamp'], '2026-06-04T12:00:00.000Z');
      expect(log.attrs['type'], 'security');
      expect(log.attrs['level'], 'warning');
      expect(log.attrs['facility'], 'auth');
      expect(msg.getChildText('body'), 'failed login from 10.0.0.1');
      final tag = msg.getChild('tag')!;
      expect(tag.attrs['name'], 'ip');
      expect(tag.attrs['value'], '10.0.0.1');
    });

    test('non-admins do not receive log events', () async {
      final bob = await bind('bob@example.com');
      var seen = 0;
      bob.events.on('element', (raw, [_]) {
        if (raw is Element &&
            raw.name == 'message' &&
            raw.getChild('log', nsEventLog) != null) {
          seen++;
        }
      });
      final n = server.logEvent(EventLog(
        id: 'evt-2',
        timestamp: DateTime.utc(2026, 6, 4, 12, 0, 1),
        message: 'admins-only',
      ));
      expect(n, 0);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(seen, 0);
    });

    test('logEvent emits a `log` event on the server even with no admins '
        'online', () async {
      final captured = <Element>[];
      server.events.on('log', (Object? stanza, [Object? _]) {
        captured.add(stanza! as Element);
      });
      final n = server.logEvent(EventLog(
        id: 'evt-3',
        timestamp: DateTime.utc(2026, 6, 4, 12, 0, 2),
        level: 'info',
        message: 'startup ok',
      ));
      expect(n, 0);
      expect(captured.length, 1);
      final log = captured.single.getChild('log', nsEventLog)!;
      expect(log.attrs['id'], 'evt-3');
      expect(log.attrs['level'], 'info');
    });
  });
}
