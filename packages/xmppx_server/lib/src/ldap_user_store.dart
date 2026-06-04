// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'user_store.dart';

/// Pluggable LDAP bind primitive. The default [TcpLdapBinder] speaks
/// LDAPv3 simple bind over a fresh TCP connection per call. Tests can
/// inject a fake binder to avoid running a real directory server.
abstract class LdapBinder {
  /// Attempt an LDAPv3 simple bind as [dn] with [password]. Resolves
  /// `true` on `resultCode = 0` (success), `false` on any other code
  /// or transport failure. Never throws.
  Future<bool> bind(String dn, String password);

  /// Release any pooled resources. Default no-op.
  Future<void> close() async {}
}

/// Read-only [UserStore] backed by an LDAP directory.
///
/// xmppx authenticates PLAIN logins by binding to the directory as
/// `dnTemplate.replaceAll('{user}', user)` with the supplied password.
/// All mutating ops (register, setPassword, deleteUser, disable) are
/// disabled — administer accounts in the directory itself.
///
/// SCRAM is unsupported because LDAP does not expose cleartext
/// passwords to the server: [lookupPassword] always returns `null`, so
/// only the PLAIN mechanism (over TLS) will succeed.
class LdapUserStore implements UserStore {
  LdapUserStore({
    required this.binder,
    required this.dnTemplate,
    Iterable<String> seedUsers = const <String>[],
  }) : _knownUsers = Set<String>.of(seedUsers);

  final LdapBinder binder;

  /// Distinguished-Name template with a `{user}` placeholder, e.g.
  /// `'uid={user},ou=people,dc=example,dc=com'`.
  final String dnTemplate;

  /// Local cache populated lazily on every successful bind so admin
  /// listings have something to show. LDAP enumeration is intentionally
  /// out of scope; [listUsers] only returns users that have
  /// authenticated at least once during this process lifetime, plus
  /// any names passed via [seedUsers].
  final Set<String> _knownUsers;

  String _dnFor(String user) => dnTemplate.replaceAll('{user}', user);

  @override
  FutureOr<bool> authenticatePlain({
    required String user,
    required String password,
    required String domain,
  }) async {
    final ok = await binder.bind(_dnFor(user), password);
    if (ok) _knownUsers.add(user);
    return ok;
  }

  @override
  String? lookupPassword(String user) => null;

  @override
  bool exists(String user) => _knownUsers.contains(user);

  @override
  bool register(String user, String password) => false;

  @override
  String issueFastToken(String user) => '';

  @override
  bool validateFastToken(String user, String token) => false;

  @override
  String? lookupFastToken(String user) => null;

  @override
  Iterable<String> listUsers() => _knownUsers;

  @override
  bool deleteUser(String user) => false;

  @override
  bool setPassword(String user, String password) => false;

  @override
  bool disableUser(String user) => false;

  @override
  bool reenableUser(String user) => false;

  @override
  bool isDisabled(String user) => false;

  @override
  Iterable<String> listDisabledUsers() => const <String>[];
}

/// LDAPv3 simple-bind client. One TCP connection per [bind] call (no
/// pooling). Adequate for low/medium login rates; replace with a
/// pooled implementation if you outgrow it.
class TcpLdapBinder implements LdapBinder {
  TcpLdapBinder({
    required this.host,
    this.port = 389,
    this.timeout = const Duration(seconds: 5),
  });

  final String host;
  final int port;
  final Duration timeout;

  @override
  Future<bool> bind(String dn, String password) async {
    Socket? socket;
    try {
      socket = await Socket.connect(host, port, timeout: timeout);
      final req = _encodeBindRequest(messageId: 1, dn: dn, password: password);
      socket.add(req);
      await socket.flush();
      final buf = BytesBuilder();
      await for (final chunk in socket.timeout(timeout)) {
        buf.add(chunk);
        final code = _tryParseBindResultCode(buf.toBytes());
        if (code != null) return code == 0;
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      try {
        await socket?.close();
      } catch (_) {}
    }
  }

  @override
  Future<void> close() async {}
}

// ---- BER primitives (minimal subset used by LDAPv3 simple bind) ----

const int _tagInteger = 0x02;
const int _tagOctetString = 0x04;
const int _tagSequence = 0x30; // constructed
const int _tagBindRequest = 0x60; // [APPLICATION 0] constructed
const int _tagBindResponse = 0x61; // [APPLICATION 1] constructed
const int _tagSimpleAuth = 0x80; // [0] primitive

Uint8List _encodeBindRequest({
  required int messageId,
  required String dn,
  required String password,
}) {
  final dnBytes = utf8.encode(dn);
  final pwBytes = utf8.encode(password);

  final body = BytesBuilder();
  body.add(_encodeTLV(_tagInteger, _encodeInteger(3))); // version=3
  body.add(_encodeTLV(_tagOctetString, dnBytes)); // bind DN
  body.add(_encodeTLV(_tagSimpleAuth, pwBytes)); // [0] simple

  final bindReq = _encodeTLV(_tagBindRequest, body.toBytes());

  final msg = BytesBuilder();
  msg.add(_encodeTLV(_tagInteger, _encodeInteger(messageId)));
  msg.add(bindReq);

  return Uint8List.fromList(_encodeTLV(_tagSequence, msg.toBytes()));
}

List<int> _encodeInteger(int value) {
  if (value == 0) return const [0];
  final bytes = <int>[];
  var v = value;
  while (v != 0) {
    bytes.insert(0, v & 0xFF);
    v >>= 8;
  }
  // Two's-complement positive guard.
  if ((bytes.first & 0x80) != 0) bytes.insert(0, 0);
  return bytes;
}

List<int> _encodeTLV(int tag, List<int> content) {
  final out = <int>[tag];
  final len = content.length;
  if (len < 128) {
    out.add(len);
  } else {
    final lb = <int>[];
    var l = len;
    while (l != 0) {
      lb.insert(0, l & 0xFF);
      l >>= 8;
    }
    out.add(0x80 | lb.length);
    out.addAll(lb);
  }
  out.addAll(content);
  return out;
}

/// Return the LDAP resultCode if [bytes] contains a complete
/// LDAPMessage carrying a BindResponse; otherwise null.
int? _tryParseBindResultCode(Uint8List bytes) {
  final cursor = _Cursor(bytes);
  final outer = cursor.readTL();
  if (outer == null || outer.tag != _tagSequence) return null;
  if (cursor.remaining < outer.length) return null;
  final body = _Cursor(bytes.sublist(cursor.pos, cursor.pos + outer.length));

  // messageID INTEGER
  final mid = body.readTLV();
  if (mid == null || mid.tag != _tagInteger) return null;

  // BindResponse [APPLICATION 1] SEQUENCE { resultCode ENUMERATED, ... }
  final resp = body.readTL();
  if (resp == null || resp.tag != _tagBindResponse) return null;
  final respBody = _Cursor(Uint8List.fromList(body.peek(resp.length)));
  final code = respBody.readTLV();
  if (code == null) return null;
  // resultCode ENUMERATED is encoded like INTEGER (tag 0x0A); some
  // servers use INTEGER (0x02). Accept either.
  if (code.tag != 0x0A && code.tag != _tagInteger) return null;
  return _decodeInteger(code.value);
}

int _decodeInteger(List<int> bytes) {
  if (bytes.isEmpty) return 0;
  var v = 0;
  for (final b in bytes) {
    v = (v << 8) | b;
  }
  return v;
}

class _TL {
  _TL(this.tag, this.length);
  final int tag;
  final int length;
}

class _TLV {
  _TLV(this.tag, this.value);
  final int tag;
  final List<int> value;
}

class _Cursor {
  _Cursor(this.bytes);
  final Uint8List bytes;
  int pos = 0;

  int get remaining => bytes.length - pos;

  _TL? readTL() {
    if (remaining < 2) return null;
    final tag = bytes[pos++];
    var len = bytes[pos++];
    if ((len & 0x80) != 0) {
      final n = len & 0x7F;
      if (remaining < n) return null;
      len = 0;
      for (var i = 0; i < n; i++) {
        len = (len << 8) | bytes[pos++];
      }
    }
    return _TL(tag, len);
  }

  _TLV? readTLV() {
    final tl = readTL();
    if (tl == null) return null;
    if (remaining < tl.length) return null;
    final v = bytes.sublist(pos, pos + tl.length);
    pos += tl.length;
    return _TLV(tl.tag, v);
  }

  List<int> peek(int n) {
    return bytes.sublist(pos, pos + n);
  }
}
