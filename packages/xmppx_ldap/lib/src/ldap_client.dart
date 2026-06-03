// Minimal LDAPv3 client: opens a TCP connection, sends a BindRequest with
// simple authentication, parses the BindResponse, and disconnects.
//
// References:
//   RFC 4511 §4.2  (BindRequest / BindResponse)
//   RFC 4511 §4.3  (UnbindRequest)
//
// Out of scope (deliberately): StartTLS, LDAPS, controls, SASL bind,
// search/modify/add/delete, paging. This adapter exists to verify user
// credentials against an external directory; nothing more.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'ber.dart';

/// Outcome of a simple-bind attempt.
class LdapBindResult {
  const LdapBindResult({
    required this.code,
    required this.matchedDn,
    required this.diagnosticMessage,
  });

  final LdapResultCode code;
  final String matchedDn;
  final String diagnosticMessage;

  bool get success => code == LdapResultCode.success;

  @override
  String toString() =>
      'LdapBindResult($code, matchedDn=$matchedDn, msg=$diagnosticMessage)';
}

/// Synchronous, single-bind client. Each [simpleBind] call opens a fresh
/// connection. This trades throughput for trivial concurrency safety —
/// suitable for authentication-only use where each PLAIN exchange is
/// independent.
class LdapClient {
  LdapClient({
    required this.host,
    this.port = 389,
    this.connectTimeout = const Duration(seconds: 5),
    this.responseTimeout = const Duration(seconds: 10),
  });

  final String host;
  final int port;
  final Duration connectTimeout;
  final Duration responseTimeout;

  Future<LdapBindResult> simpleBind({
    required String bindDn,
    required String password,
  }) async {
    final socket = await Socket.connect(host, port, timeout: connectTimeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    try {
      final req = _buildBindRequest(messageId: 1, bindDn: bindDn, password: password);
      socket.add(req);
      await socket.flush();
      final resp = await _readOneLdapMessage(socket)
          .timeout(responseTimeout);
      // Best-effort unbind; failures here are irrelevant to the bind result.
      try {
        socket.add(_buildUnbindRequest(messageId: 2));
        await socket.flush();
      } catch (_) {}
      return _parseBindResponse(resp);
    } finally {
      await socket.close();
      socket.destroy();
    }
  }
}

// -- helpers --------------------------------------------------------------

Uint8List _buildBindRequest({
  required int messageId,
  required String bindDn,
  required String password,
}) {
  // BindRequest [APPLICATION 0] SEQUENCE {
  //   version  INTEGER (3),
  //   name     LDAPDN,
  //   authentication CHOICE { simple [0] OCTET STRING }
  // }
  final body = encodeApplicationSequence(0, <Uint8List>[
    encodeInteger(3),
    encodeOctetString(bindDn),
    encodeOctetString(password, tag: tagContextPrimitive(0)),
  ]);
  return encodeSequence(<Uint8List>[encodeInteger(messageId), body]);
}

Uint8List _buildUnbindRequest({required int messageId}) {
  // UnbindRequest [APPLICATION 2] NULL  (primitive, zero-length).
  final body = berTlv(tagApplicationPrimitive(2), const <int>[]);
  return encodeSequence(<Uint8List>[encodeInteger(messageId), body]);
}

LdapBindResult _parseBindResponse(Uint8List msg) {
  final outer = readTlv(msg, 0).tlv;
  if (outer.tag != tagSequence) {
    throw FormatException('LDAPMessage: expected SEQUENCE, got ${outer.tag}');
  }
  final inner = readAll(outer.content);
  if (inner.length < 2) {
    throw FormatException('LDAPMessage: missing protocolOp');
  }
  final op = inner[1];
  // BindResponse is [APPLICATION 1] constructed.
  if (op.tag != tagApplicationConstructed(1)) {
    throw FormatException(
      'Expected BindResponse (0x61), got 0x${op.tag.toRadixString(16)}',
    );
  }
  final fields = readAll(op.content);
  if (fields.length < 3) {
    throw FormatException('BindResponse: too few fields (${fields.length})');
  }
  final code = LdapResultCode.fromValue(decodeInteger(fields[0].content));
  final matched = decodeOctetString(fields[1].content);
  final diag = decodeOctetString(fields[2].content);
  return LdapBindResult(code: code, matchedDn: matched, diagnosticMessage: diag);
}

/// Read exactly one LDAPMessage (one outer SEQUENCE) from [socket].
Future<Uint8List> _readOneLdapMessage(Socket socket) async {
  final completer = Completer<Uint8List>();
  final buf = BytesBuilder();
  late StreamSubscription<List<int>> sub;
  sub = socket.listen(
    (chunk) {
      buf.add(chunk);
      try {
        final bytes = buf.toBytes();
        final r = _tryReadOneMessage(bytes);
        if (r != null && !completer.isCompleted) {
          completer.complete(r);
          sub.cancel();
        }
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    },
    onError: (Object e, StackTrace st) {
      if (!completer.isCompleted) completer.completeError(e, st);
    },
    onDone: () {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('LDAP connection closed before BindResponse'),
        );
      }
    },
  );
  return completer.future;
}

/// Returns the first complete LDAPMessage in [bytes], or null if more
/// data is needed. Throws on framing corruption.
Uint8List? _tryReadOneMessage(Uint8List bytes) {
  if (bytes.length < 2) return null;
  if (bytes[0] != tagSequence) {
    throw FormatException(
      'LDAP framing: expected 0x30, got 0x${bytes[0].toRadixString(16)}',
    );
  }
  // Parse the length header to determine total message size.
  var p = 1;
  final first = bytes[p++];
  int len;
  if (first < 0x80) {
    len = first;
  } else {
    final n = first & 0x7F;
    if (n == 0 || n > 4) {
      throw FormatException('LDAP framing: bad length form $first');
    }
    if (bytes.length < p + n) return null;
    len = 0;
    for (var i = 0; i < n; i++) {
      len = (len << 8) | bytes[p++];
    }
  }
  final total = p + len;
  if (bytes.length < total) return null;
  return Uint8List.sublistView(bytes, 0, total);
}
