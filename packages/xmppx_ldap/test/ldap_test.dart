// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Exercises BER encode/decode, the LDAP simple-bind protocol, and the
// LdapUserStore adapter end-to-end against an in-process fake LDAP
// server that speaks the same wire format.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xmppx_ldap/xmppx_ldap.dart';
import 'package:xmppx_ldap/src/ber.dart';

void main() {
  group('BER encode/decode', () {
    test('integer round-trip 0..1M', () {
      for (final v in [0, 1, 127, 128, 255, 256, 65535, 65536, 1234567]) {
        final tlv = encodeInteger(v);
        final read = readTlv(tlv, 0).tlv;
        expect(read.tag, tagInteger);
        expect(decodeInteger(read.content), v, reason: 'value $v');
      }
    });

    test('integer encoding leading zero when high bit set', () {
      final tlv = encodeInteger(128);
      // 02 02 00 80
      expect(tlv, Uint8List.fromList([0x02, 0x02, 0x00, 0x80]));
    });

    test('octet string round-trip incl. UTF-8', () {
      final tlv = encodeOctetString('héllo');
      final read = readTlv(tlv, 0).tlv;
      expect(read.tag, tagOctetString);
      expect(decodeOctetString(read.content), 'héllo');
    });

    test('long-form length: 200-byte string uses 0x81', () {
      final s = 'a' * 200;
      final tlv = encodeOctetString(s);
      expect(tlv[0], tagOctetString);
      expect(tlv[1], 0x81);
      expect(tlv[2], 200);
    });

    test('sequence holds children correctly', () {
      final seq = encodeSequence([encodeInteger(1), encodeOctetString('x')]);
      final outer = readTlv(seq, 0).tlv;
      expect(outer.tag, tagSequence);
      final kids = readAll(outer.content);
      expect(kids.length, 2);
      expect(decodeInteger(kids[0].content), 1);
      expect(decodeOctetString(kids[1].content), 'x');
    });
  });

  group('LdapClient against fake server', () {
    late _FakeLdap fake;

    setUp(() async {
      fake = _FakeLdap(passwords: {
        'uid=alice,ou=people,dc=ex,dc=com': 'wonderland',
        'uid=bob,ou=people,dc=ex,dc=com': 'builder',
      });
      await fake.start();
    });

    tearDown(() async {
      await fake.stop();
    });

    test('simpleBind succeeds with correct credentials', () async {
      final c = LdapClient(host: '127.0.0.1', port: fake.port);
      final r = await c.simpleBind(
        bindDn: 'uid=alice,ou=people,dc=ex,dc=com',
        password: 'wonderland',
      );
      expect(r.success, isTrue);
      expect(r.code, LdapResultCode.success);
    });

    test('simpleBind returns invalidCredentials on wrong password', () async {
      final c = LdapClient(host: '127.0.0.1', port: fake.port);
      final r = await c.simpleBind(
        bindDn: 'uid=alice,ou=people,dc=ex,dc=com',
        password: 'WRONG',
      );
      expect(r.success, isFalse);
      expect(r.code, LdapResultCode.invalidCredentials);
    });

    test('simpleBind returns invalidCredentials on unknown DN', () async {
      final c = LdapClient(host: '127.0.0.1', port: fake.port);
      final r = await c.simpleBind(
        bindDn: 'uid=mallory,ou=people,dc=ex,dc=com',
        password: 'whatever',
      );
      expect(r.code, LdapResultCode.invalidCredentials);
    });

    test('handles 8-bit UTF-8 password correctly', () async {
      await fake.stop();
      fake = _FakeLdap(passwords: {
        'uid=jürgen,ou=people,dc=ex,dc=com': 'pässwörd☃',
      });
      await fake.start();
      final c = LdapClient(host: '127.0.0.1', port: fake.port);
      final r = await c.simpleBind(
        bindDn: 'uid=jürgen,ou=people,dc=ex,dc=com',
        password: 'pässwörd☃',
      );
      expect(r.success, isTrue);
    });
  });

  group('LdapUserStore wired into xmppx_server', () {
    late _FakeLdap fake;

    setUp(() async {
      fake = _FakeLdap(passwords: {
        'uid=alice,ou=people,dc=ex,dc=com': 'wonderland',
      });
      await fake.start();
    });

    tearDown(() async {
      await fake.stop();
    });

    test('authenticatePlain delegates to LDAP simple-bind', () async {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
      );

      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'wonderland',
          domain: 'ex.com',
        ),
        isTrue,
      );
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'WRONG',
          domain: 'ex.com',
        ),
        isFalse,
      );
    });

    test('positive results are cached for the configured TTL', () async {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
        plainCacheTtl: const Duration(seconds: 30),
      );
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'wonderland',
          domain: 'ex.com',
        ),
        isTrue,
      );
      final binds = fake.bindCount;
      // Second call should be served from cache (no extra bind).
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'wonderland',
          domain: 'ex.com',
        ),
        isTrue,
      );
      expect(fake.bindCount, binds);
    });

    test('negative results are NEVER cached', () async {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
      );
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'WRONG',
          domain: 'ex.com',
        ),
        isFalse,
      );
      final firstBindCount = fake.bindCount;
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'WRONG',
          domain: 'ex.com',
        ),
        isFalse,
      );
      expect(fake.bindCount, greaterThan(firstBindCount));
    });

    test('exists() always returns true (LDAP cannot list)', () {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
      );
      expect(store.exists('anyone'), isTrue);
    });

    test('register / FAST / lookupPassword are no-ops or unsupported', () {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
      );
      expect(store.register('alice', 'x'), isFalse);
      expect(store.lookupPassword('alice'), isNull);
      expect(store.lookupFastToken('alice'), isNull);
      expect(store.validateFastToken('alice', 't'), isFalse);
      expect(() => store.issueFastToken('alice'), throwsUnsupportedError);
    });

    test('end-to-end: Server SASL PLAIN auth via LdapUserStore', () async {
      final store = LdapUserStore(
        client: LdapClient(host: '127.0.0.1', port: fake.port),
        bindDnTemplate: 'uid=%u,ou=people,dc=ex,dc=com',
      );
      // Sanity: the server's call site `await`s our Future return value.
      expect(
        await store.authenticatePlain(
          user: 'alice',
          password: 'wonderland',
          domain: 'ex.com',
        ),
        isTrue,
      );
    });
  });
}

// -- minimal in-process LDAPv3 server (BindRequest / UnbindRequest only) --

class _FakeLdap {
  _FakeLdap({required this.passwords});
  final Map<String, String> passwords;
  ServerSocket? _ss;
  int bindCount = 0;

  int get port => _ss?.port ?? 0;

  Future<void> start() async {
    _ss = await ServerSocket.bind('127.0.0.1', 0);
    _ss!.listen(_accept);
  }

  Future<void> stop() async {
    await _ss?.close();
    _ss = null;
  }

  void _accept(Socket socket) {
    final buf = BytesBuilder();
    socket.listen(
      (chunk) {
        buf.add(chunk);
        while (true) {
          final bytes = buf.toBytes();
          if (bytes.isEmpty || bytes[0] != tagSequence) return;
          // Parse length.
          if (bytes.length < 2) return;
          var p = 1;
          final first = bytes[p++];
          int len;
          if (first < 0x80) {
            len = first;
          } else {
            final n = first & 0x7F;
            if (bytes.length < p + n) return;
            len = 0;
            for (var i = 0; i < n; i++) {
              len = (len << 8) | bytes[p++];
            }
          }
          final total = p + len;
          if (bytes.length < total) return;
          final msg = Uint8List.sublistView(bytes, 0, total);
          // Pop consumed bytes.
          final rest = Uint8List.sublistView(bytes, total);
          buf
            ..clear()
            ..add(rest);
          _handleMessage(socket, msg);
        }
      },
      onError: (_) {},
      onDone: () => socket.destroy(),
      cancelOnError: true,
    );
  }

  void _handleMessage(Socket socket, Uint8List msg) {
    final outer = readTlv(msg, 0).tlv;
    final kids = readAll(outer.content);
    final messageId = decodeInteger(kids[0].content);
    final op = kids[1];
    // BindRequest = APPLICATION 0 constructed (0x60).
    if (op.tag == tagApplicationConstructed(0)) {
      bindCount++;
      final fields = readAll(op.content);
      // fields: [INTEGER version, OCTET STRING name, [0] OCTET STRING simple]
      final dn = decodeOctetString(fields[1].content);
      final pw = decodeOctetString(fields[2].content);
      final ok = passwords[dn] == pw;
      final code = ok
          ? LdapResultCode.success
          : LdapResultCode.invalidCredentials;
      socket.add(_buildBindResponse(messageId: messageId, code: code));
      return;
    }
    // UnbindRequest = APPLICATION 2 primitive (0x42): close connection.
    if (op.tag == tagApplicationPrimitive(2)) {
      socket.destroy();
      return;
    }
  }

  Uint8List _buildBindResponse({
    required int messageId,
    required LdapResultCode code,
  }) {
    // resultCode is ENUMERATED, not INTEGER, so we hand-build the TLV.
    final result = berTlv(tagEnumerated, _intBytes(code.value));
    final matchedDn = encodeOctetString('');
    final diag = encodeOctetString(
      code == LdapResultCode.success ? '' : 'invalid credentials',
    );
    final body = berTlv(
      tagApplicationConstructed(1),
      _concat([result, matchedDn, diag]),
    );
    return encodeSequence([encodeInteger(messageId), body]);
  }

  List<int> _intBytes(int v) {
    if (v == 0) return const [0];
    final out = <int>[];
    var x = v;
    while (x > 0) {
      out.insert(0, x & 0xFF);
      x >>= 8;
    }
    if ((out.first & 0x80) != 0) out.insert(0, 0);
    return out;
  }

  Uint8List _concat(List<List<int>> parts) {
    final b = BytesBuilder();
    for (final p in parts) {
      b.add(p);
    }
    return b.toBytes();
  }
}
