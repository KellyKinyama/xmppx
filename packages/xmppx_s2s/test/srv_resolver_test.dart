@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:xmppx_s2s/src/srv_resolver.dart'
    show decodeSrvResponse, encodeSrvQuery;

void main() {
  group('SRV query encoder', () {
    test('encodes _xmpp-server._tcp.example.org with QTYPE=SRV', () {
      final q = encodeSrvQuery(0x1234, '_xmpp-server._tcp.example.org');
      // Header.
      expect(q[0], 0x12);
      expect(q[1], 0x34);
      expect(q[2], 0x01); // RD=1
      expect((q[4] << 8) | q[5], 1); // QDCOUNT=1
      // QNAME labels: _xmpp-server, _tcp, example, org, 0
      expect(q[12], 12); // length of "_xmpp-server"
      // Tail: 0x00 (root) + qtype(0x0021 SRV) + qclass(0x0001 IN).
      expect(q[q.length - 5], 0x00);
      expect((q[q.length - 4] << 8) | q[q.length - 3], 33);
      expect((q[q.length - 2] << 8) | q[q.length - 1], 1);
    });
  });

  group('SRV response decoder', () {
    test('parses a single-record response with name compression', () {
      // Synthesise: id=0xAB12, flags=0x8180 (response, no error),
      // QD=1, AN=1, NS=0, AR=0.
      // QNAME = _xmpp-server._tcp.example.org. (compressed only on
      // the answer's RDATA target, so the qname is full here).
      final query = encodeSrvQuery(0xAB12, '_xmpp-server._tcp.example.org');
      final qnameLen = query.length - 12 - 4; // strip header + qtype/qclass
      final qname = query.sublist(12, 12 + qnameLen);

      final b = BytesBuilder();
      b.addByte(0xAB); b.addByte(0x12);
      b.addByte(0x81); b.addByte(0x80);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00);
      b.addByte(0x00); b.addByte(0x00);
      // Question.
      b.add(qname);
      b.addByte(0x00); b.addByte(0x21); // SRV
      b.addByte(0x00); b.addByte(0x01); // IN
      // Answer:
      //   NAME = pointer to question (offset 12, encoded 0xC00C).
      //   TYPE = SRV(33), CLASS = IN(1), TTL = 300.
      //   RDLENGTH = 2+2+2+len(target)+1
      //   RDATA = priority(10) weight(5) port(5222) target("xmpp.example.org.")
      b.addByte(0xC0); b.addByte(0x0C);
      b.addByte(0x00); b.addByte(0x21);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00); b.addByte(0x01); b.addByte(0x2C);
      // Target name (uncompressed for simplicity).
      final target = <int>[]
        ..add(4)
        ..addAll('xmpp'.codeUnits)
        ..add(7)
        ..addAll('example'.codeUnits)
        ..add(3)
        ..addAll('org'.codeUnits)
        ..add(0);
      final rdlength = 2 + 2 + 2 + target.length;
      b.addByte((rdlength >> 8) & 0xff);
      b.addByte(rdlength & 0xff);
      // priority=10, weight=5, port=5222.
      b.addByte(0x00); b.addByte(0x0A);
      b.addByte(0x00); b.addByte(0x05);
      b.addByte(0x14); b.addByte(0x66);
      b.add(target);

      final records = decodeSrvResponse(Uint8List.fromList(b.toBytes()), 0xAB12);
      expect(records, hasLength(1));
      expect(records.single.priority, 10);
      expect(records.single.weight, 5);
      expect(records.single.port, 5222);
      expect(records.single.target, 'xmpp.example.org');
    });

    test('drops "." target (RFC 2782 explicit-unavailable)', () {
      final query = encodeSrvQuery(0x0001, '_xmpp-server._tcp.example.org');
      final qnameLen = query.length - 12 - 4;
      final qname = query.sublist(12, 12 + qnameLen);
      final b = BytesBuilder();
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x81); b.addByte(0x80);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00);
      b.addByte(0x00); b.addByte(0x00);
      b.add(qname);
      b.addByte(0x00); b.addByte(0x21);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0xC0); b.addByte(0x0C);
      b.addByte(0x00); b.addByte(0x21);
      b.addByte(0x00); b.addByte(0x01);
      b.addByte(0x00); b.addByte(0x00); b.addByte(0x00); b.addByte(0x3C);
      // Target = "." (root only, 1 byte 0x00).
      final target = <int>[0];
      final rdlength = 6 + target.length;
      b.addByte(0x00); b.addByte(rdlength);
      b.addByte(0x00); b.addByte(0x00);
      b.addByte(0x00); b.addByte(0x00);
      b.addByte(0x14); b.addByte(0x66);
      b.add(target);
      final records = decodeSrvResponse(Uint8List.fromList(b.toBytes()), 1);
      expect(records, isEmpty);
    });

    test('rejects response with mismatched transaction id', () {
      final r = decodeSrvResponse(Uint8List.fromList(List.filled(20, 0)), 1);
      expect(r, isEmpty);
    });
  });
}
