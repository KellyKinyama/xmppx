// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Tests for the C102 LdapUserStore + TcpLdapBinder.
//
// A minimal in-process LDAP listener decodes the inbound BindRequest
// just enough to compare DN + password against a map, then sends back
// a BindResponse with resultCode = 0 (success) or 49 (invalidCredentials).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xmppx_server/xmppx_server.dart';

class _FakeLdap {
  _FakeLdap(this.creds);
  final Map<String, String> creds; // dn -> password
  ServerSocket? _ss;
  int get port => _ss!.port;

  Future<void> start() async {
    _ss = await ServerSocket.bind('127.0.0.1', 0);
    _ss!.listen((socket) {
      final buf = BytesBuilder();
      socket.listen(
        (chunk) {
          buf.add(chunk);
          final response = _maybeHandle(buf.toBytes());
          if (response != null) {
            socket.add(response);
            socket.flush().then((_) => socket.close());
          }
        },
        onError: (_) => socket.destroy(),
        cancelOnError: true,
      );
    });
  }

  Future<void> stop() async {
    await _ss?.close();
    _ss = null;
  }

  /// Decode a complete LDAPMessage{messageID, BindRequest{ver, dn, [0]pw}}
  /// from [bytes] and return an encoded BindResponse, or null if the
  /// frame is incomplete.
  Uint8List? _maybeHandle(Uint8List bytes) {
    var pos = 0;
    int? readLen() {
      if (pos >= bytes.length) return null;
      var l = bytes[pos++];
      if ((l & 0x80) == 0) return l;
      final n = l & 0x7F;
      if (pos + n > bytes.length) return null;
      l = 0;
      for (var i = 0; i < n; i++) {
        l = (l << 8) | bytes[pos++];
      }
      return l;
    }

    int? readInt() {
      if (pos >= bytes.length || bytes[pos] != 0x02) return null;
      pos++;
      final n = readLen();
      if (n == null || pos + n > bytes.length) return null;
      var v = 0;
      for (var i = 0; i < n; i++) {
        v = (v << 8) | bytes[pos++];
      }
      return v;
    }

    String? readOctet(int expectedTag) {
      if (pos >= bytes.length || bytes[pos] != expectedTag) return null;
      pos++;
      final n = readLen();
      if (n == null || pos + n > bytes.length) return null;
      final s = utf8.decode(bytes.sublist(pos, pos + n));
      pos += n;
      return s;
    }

    if (bytes.isEmpty || bytes[0] != 0x30) return null;
    pos = 1;
    final outerLen = readLen();
    if (outerLen == null || pos + outerLen > bytes.length) return null;

    final msgId = readInt();
    if (msgId == null) return null;

    if (pos >= bytes.length || bytes[pos] != 0x60) return null;
    pos++;
    final brLen = readLen();
    if (brLen == null || pos + brLen > bytes.length) return null;

    final version = readInt();
    final dn = readOctet(0x04);
    final pw = readOctet(0x80);
    if (version == null || dn == null || pw == null) return null;

    final expected = creds[dn];
    final code = (expected != null && expected == pw) ? 0 : 49;

    return _encodeBindResponse(msgId, code);
  }
}

Uint8List _encodeBindResponse(int messageId, int resultCode) {
  List<int> tlv(int tag, List<int> v) {
    final out = <int>[tag];
    final len = v.length;
    if (len < 128) {
      out.add(len);
    } else {
      final lb = <int>[];
      var l = len;
      while (l != 0) {
        lb.insert(0, l & 0xFF);
        l >>= 8;
      }
      out
        ..add(0x80 | lb.length)
        ..addAll(lb);
    }
    out.addAll(v);
    return out;
  }

  List<int> intBytes(int v) {
    if (v == 0) return [0];
    final b = <int>[];
    var x = v;
    while (x != 0) {
      b.insert(0, x & 0xFF);
      x >>= 8;
    }
    if ((b.first & 0x80) != 0) b.insert(0, 0);
    return b;
  }

  // BindResponse body: resultCode ENUMERATED, matchedDN "", diagMsg ""
  final body = <int>[]
    ..addAll(tlv(0x0A, intBytes(resultCode)))
    ..addAll(tlv(0x04, const <int>[]))
    ..addAll(tlv(0x04, const <int>[]));
  final bindResp = tlv(0x61, body);

  final msg = <int>[]
    ..addAll(tlv(0x02, intBytes(messageId)))
    ..addAll(bindResp);

  return Uint8List.fromList(tlv(0x30, msg));
}

class _FakeBinder implements LdapBinder {
  _FakeBinder(this.creds);
  final Map<String, String> creds;
  int calls = 0;
  String? lastDn;
  @override
  Future<bool> bind(String dn, String password) async {
    calls++;
    lastDn = dn;
    final expected = creds[dn];
    return expected != null && expected == password;
  }

  @override
  Future<void> close() async {}
}

void main() {
  group('xmppx C102 LdapUserStore', () {
    test('authenticatePlain delegates to binder using dnTemplate', () async {
      final binder = _FakeBinder({
        'uid=alice,ou=people,dc=example,dc=com': 'pw1',
      });
      final store = LdapUserStore(
        binder: binder,
        dnTemplate: 'uid={user},ou=people,dc=example,dc=com',
      );

      expect(
        await store.authenticatePlain(
            user: 'alice', password: 'pw1', domain: 'example.com'),
        isTrue,
      );
      expect(binder.lastDn, 'uid=alice,ou=people,dc=example,dc=com');

      expect(
        await store.authenticatePlain(
            user: 'alice', password: 'wrong', domain: 'example.com'),
        isFalse,
      );
      expect(
        await store.authenticatePlain(
            user: 'ghost', password: 'x', domain: 'example.com'),
        isFalse,
      );
      expect(binder.calls, 3);
    });

    test('store is read-only: mutating ops are no-ops', () async {
      final store = LdapUserStore(
        binder: _FakeBinder(const {}),
        dnTemplate: 'uid={user},dc=ex,dc=com',
      );
      expect(store.register('x', 'y'), isFalse);
      expect(store.setPassword('x', 'y'), isFalse);
      expect(store.deleteUser('x'), isFalse);
      expect(store.disableUser('x'), isFalse);
      expect(store.lookupPassword('x'), isNull);
      expect(store.issueFastToken('x'), '');
      expect(store.lookupFastToken('x'), isNull);
    });

    test('listUsers reflects seedUsers + successful logins', () async {
      final binder = _FakeBinder({
        'uid=bob,dc=ex,dc=com': 'pw',
      });
      final store = LdapUserStore(
        binder: binder,
        dnTemplate: 'uid={user},dc=ex,dc=com',
        seedUsers: ['alice'],
      );

      expect(store.listUsers().toSet(), {'alice'});
      expect(store.exists('bob'), isFalse);

      await store.authenticatePlain(
          user: 'bob', password: 'pw', domain: 'example.com');
      expect(store.exists('bob'), isTrue);
      expect(store.listUsers().toSet(), {'alice', 'bob'});

      // Failed bind does not add to known users.
      await store.authenticatePlain(
          user: 'carol', password: 'wrong', domain: 'example.com');
      expect(store.exists('carol'), isFalse);
    });

    test('TcpLdapBinder talks LDAPv3 simple bind against a fake server',
        () async {
      final ldap = _FakeLdap({
        'uid=alice,dc=ex,dc=com': 'pw1',
        'uid=bob,dc=ex,dc=com': 'pw2',
      });
      await ldap.start();
      addTearDown(ldap.stop);

      final binder = TcpLdapBinder(host: '127.0.0.1', port: ldap.port);
      expect(await binder.bind('uid=alice,dc=ex,dc=com', 'pw1'), isTrue);
      expect(await binder.bind('uid=alice,dc=ex,dc=com', 'wrong'), isFalse);
      expect(await binder.bind('uid=ghost,dc=ex,dc=com', 'x'), isFalse);
    });

    test('TcpLdapBinder returns false on connection refused', () async {
      // Bind a socket and immediately release the port to almost-certainly
      // give us an unused port number.
      final probe = await ServerSocket.bind('127.0.0.1', 0);
      final port = probe.port;
      await probe.close();

      final binder = TcpLdapBinder(
        host: '127.0.0.1',
        port: port,
        timeout: const Duration(seconds: 1),
      );
      expect(await binder.bind('uid=x,dc=ex,dc=com', 'pw'), isFalse);
    });
  });
}
