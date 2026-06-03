// Minimal BER encoder/decoder covering only the subset of ASN.1 needed for
// LDAPv3 simple-bind (RFC 4511 §4.2): SEQUENCE, INTEGER, OCTET STRING,
// ENUMERATED, plus APPLICATION- and CONTEXT-tagged variants.
//
// This is intentionally not a general BER toolkit. It implements the
// definite-length encoding only and rejects long-form lengths beyond 4
// octets (i.e. payloads ≥ 2³² bytes — never seen on LDAP).

import 'dart:convert';
import 'dart:typed_data';

/// LDAPv3 result codes we care about. The full list is in RFC 4511 §A.
enum LdapResultCode {
  success(0),
  operationsError(1),
  protocolError(2),
  invalidCredentials(49),
  insufficientAccessRights(50),
  unwillingToPerform(53),
  other(80);

  const LdapResultCode(this.value);
  final int value;

  static LdapResultCode fromValue(int v) {
    for (final c in values) {
      if (c.value == v) return c;
    }
    return LdapResultCode.other;
  }
}

// -- BER tag classes / numbers --------------------------------------------

const int tagInteger = 0x02;
const int tagOctetString = 0x04;
const int tagEnumerated = 0x0A;
const int tagSequence = 0x30; // universal, constructed

/// `[APPLICATION n]` constructed: class=01, constructed=1, number=n.
int tagApplicationConstructed(int n) => 0x60 | n;

/// `[APPLICATION n]` primitive.
int tagApplicationPrimitive(int n) => 0x40 | n;

/// `[n]` IMPLICIT primitive — context-specific.
int tagContextPrimitive(int n) => 0x80 | n;

// -- Encoding -------------------------------------------------------------

/// Encode a TLV with the given tag byte and pre-built [content] bytes.
Uint8List berTlv(int tag, List<int> content) {
  final out = BytesBuilder();
  out.addByte(tag);
  _writeLength(out, content.length);
  out.add(content);
  return out.toBytes();
}

void _writeLength(BytesBuilder b, int len) {
  if (len < 0x80) {
    b.addByte(len);
    return;
  }
  if (len <= 0xFF) {
    b.addByte(0x81);
    b.addByte(len);
    return;
  }
  if (len <= 0xFFFF) {
    b.addByte(0x82);
    b.addByte((len >> 8) & 0xFF);
    b.addByte(len & 0xFF);
    return;
  }
  if (len <= 0xFFFFFF) {
    b.addByte(0x83);
    b.addByte((len >> 16) & 0xFF);
    b.addByte((len >> 8) & 0xFF);
    b.addByte(len & 0xFF);
    return;
  }
  b.addByte(0x84);
  b.addByte((len >> 24) & 0xFF);
  b.addByte((len >> 16) & 0xFF);
  b.addByte((len >> 8) & 0xFF);
  b.addByte(len & 0xFF);
}

/// Encode a non-negative integer as the minimal two's-complement big-endian
/// payload (LDAP message IDs and version are always positive ≤ 2³¹).
Uint8List encodeInteger(int v) {
  if (v < 0) {
    throw ArgumentError('encodeInteger: negative not supported (got $v)');
  }
  // Convert to big-endian bytes.
  final bytes = <int>[];
  var x = v;
  if (x == 0) {
    bytes.add(0);
  } else {
    while (x > 0) {
      bytes.insert(0, x & 0xFF);
      x >>= 8;
    }
    // Prepend 0x00 to disambiguate from negative two's-complement.
    if ((bytes.first & 0x80) != 0) bytes.insert(0, 0x00);
  }
  return berTlv(tagInteger, bytes);
}

Uint8List encodeOctetString(String s, {int tag = tagOctetString}) =>
    berTlv(tag, utf8.encode(s));

Uint8List encodeSequence(List<Uint8List> children) {
  final c = BytesBuilder();
  for (final b in children) {
    c.add(b);
  }
  return berTlv(tagSequence, c.toBytes());
}

Uint8List encodeApplicationSequence(int appTag, List<Uint8List> children) {
  final c = BytesBuilder();
  for (final b in children) {
    c.add(b);
  }
  return berTlv(tagApplicationConstructed(appTag), c.toBytes());
}

// -- Decoding -------------------------------------------------------------

/// One parsed TLV cursor.
class BerTlv {
  BerTlv(this.tag, this.content);
  final int tag;
  final Uint8List content;

  bool get isConstructed => (tag & 0x20) != 0;
  int get applicationNumber => tag & 0x1F;
}

/// Read one TLV starting at [offset] in [data]. Returns the parsed TLV and
/// the offset just past its end.
({BerTlv tlv, int next}) readTlv(Uint8List data, int offset) {
  if (offset >= data.length) {
    throw FormatException('readTlv: EOF at $offset');
  }
  final tag = data[offset];
  var p = offset + 1;
  if (p >= data.length) {
    throw FormatException('readTlv: truncated length');
  }
  var first = data[p++];
  int len;
  if (first < 0x80) {
    len = first;
  } else {
    final n = first & 0x7F;
    if (n == 0 || n > 4) {
      throw FormatException('readTlv: bad length form $first');
    }
    if (p + n > data.length) {
      throw FormatException('readTlv: truncated long length');
    }
    len = 0;
    for (var i = 0; i < n; i++) {
      len = (len << 8) | data[p++];
    }
  }
  if (p + len > data.length) {
    throw FormatException(
      'readTlv: content overruns buffer (need $len at $p, have ${data.length - p})',
    );
  }
  return (
    tlv: BerTlv(tag, Uint8List.sublistView(data, p, p + len)),
    next: p + len,
  );
}

/// Parse all top-level TLVs inside [content].
List<BerTlv> readAll(Uint8List content) {
  final out = <BerTlv>[];
  var off = 0;
  while (off < content.length) {
    final r = readTlv(content, off);
    out.add(r.tlv);
    off = r.next;
  }
  return out;
}

int decodeInteger(Uint8List bytes) {
  if (bytes.isEmpty) return 0;
  var v = bytes[0] & 0x7F;
  final negative = (bytes[0] & 0x80) != 0;
  for (var i = 1; i < bytes.length; i++) {
    v = (v << 8) | bytes[i];
  }
  if (negative) {
    // Two's-complement sign-extend.
    final bits = 8 * bytes.length;
    v = v - (1 << (bits - 1));
  }
  return v;
}

String decodeOctetString(Uint8List bytes) => utf8.decode(bytes);
