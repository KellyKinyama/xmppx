// Minimal DNS SRV resolver (RFC 1035 + RFC 2782) for xmppx s2s.
//
// We only need SRV lookups for `_xmpps-server._tcp.{domain}` (XEP-0368
// direct TLS) and `_xmpp-server._tcp.{domain}` (RFC 6120 §3.2.1). The
// implementation is intentionally tiny — no caching beyond what the
// caller does, no name-compression on the query side, only SRV parsing
// on the response side. UDP only (DNS truncation on big SRV sets is
// not a real concern for XMPP — typical answers are 1–3 records).
//
// Default upstream resolver is `1.1.1.1:53` (Cloudflare). Tests should
// inject a custom [SrvResolver] implementation so they don't depend on
// real DNS.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Single SRV record. Per RFC 2782 §2 the client must:
///   - sort by ascending [priority];
///   - within a priority, pick weighted-randomly by [weight].
/// [SrvResolver.lookup] returns the list already sorted by priority and
/// shuffled within each priority bucket so callers can just iterate.
class SrvRecord {
  const SrvRecord({
    required this.priority,
    required this.weight,
    required this.port,
    required this.target,
    this.ttl = 0,
  });
  final int priority;
  final int weight;
  final int port;
  final String target;
  /// RFC 1035 TTL (seconds). 0 when unknown / not parsed.
  final int ttl;

  @override
  String toString() =>
      'SRV(prio=$priority weight=$weight target=$target:$port ttl=$ttl)';
}

abstract class SrvResolver {
  /// Resolve [name] (e.g. `_xmpp-server._tcp.example.org`). Returns an
  /// empty list when the name has no SRV record OR resolution fails —
  /// the caller should fall back to A/AAAA on the canonical port.
  Future<List<SrvRecord>> lookup(String name);
}

class UdpSrvResolver implements SrvResolver {
  UdpSrvResolver({
    InternetAddress? upstream,
    this.port = 53,
    this.timeout = const Duration(seconds: 3),
    Random? random,
  })  : upstream = upstream ?? InternetAddress('1.1.1.1'),
        _rng = random ?? Random.secure();

  final InternetAddress upstream;
  final int port;
  final Duration timeout;
  final Random _rng;

  @override
  Future<List<SrvRecord>> lookup(String name) async {
    final txId = _rng.nextInt(0xFFFF);
    final query = _encodeQuery(txId, name);
    RawDatagramSocket? sock;
    try {
      sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.send(query, upstream, port);
      final c = Completer<List<SrvRecord>>();
      late StreamSubscription<RawSocketEvent> sub;
      sub = sock.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = sock!.receive();
        if (dg == null) return;
        try {
          final records = _decodeResponse(dg.data, txId);
          if (!c.isCompleted) c.complete(records);
        } catch (_) {
          if (!c.isCompleted) c.complete(const []);
        } finally {
          sub.cancel();
        }
      });
      final result =
          await c.future.timeout(timeout, onTimeout: () => const []);
      return _sortByPriority(result);
    } catch (_) {
      return const [];
    } finally {
      sock?.close();
    }
  }

  List<SrvRecord> _sortByPriority(List<SrvRecord> records) {
    final byPrio = <int, List<SrvRecord>>{};
    for (final r in records) {
      byPrio.putIfAbsent(r.priority, () => []).add(r);
    }
    final out = <SrvRecord>[];
    final prios = byPrio.keys.toList()..sort();
    for (final p in prios) {
      final bucket = byPrio[p]!;
      out.addAll(_weightedShuffle(bucket));
    }
    return out;
  }

  List<SrvRecord> _weightedShuffle(List<SrvRecord> bucket) {
    if (bucket.length <= 1) return bucket;
    final remaining = [...bucket];
    final out = <SrvRecord>[];
    while (remaining.isNotEmpty) {
      final totalWeight = remaining.fold<int>(0, (a, r) => a + max(r.weight, 1));
      var roll = _rng.nextInt(totalWeight);
      var i = 0;
      while (i < remaining.length) {
        roll -= max(remaining[i].weight, 1);
        if (roll < 0) break;
        i++;
      }
      out.add(remaining.removeAt(i.clamp(0, remaining.length - 1)));
    }
    return out;
  }
}

/// Encode an RFC 1035 SRV query for [name] with id [txId]. Visible for
/// testing.
Uint8List encodeSrvQuery(int txId, String name) => _encodeQuery(txId, name);

/// Parse a DNS SRV response, ignoring records whose qname doesn't match
/// [expectedTxId]. Visible for testing.
List<SrvRecord> decodeSrvResponse(Uint8List bytes, int expectedTxId) =>
    _decodeResponse(bytes, expectedTxId);

Uint8List _encodeQuery(int txId, String name) {
  final b = BytesBuilder();
  // Header.
  b.addByte((txId >> 8) & 0xff);
  b.addByte(txId & 0xff);
  b.addByte(0x01); // RD=1 (recursion desired)
  b.addByte(0x00);
  b.addByte(0x00); b.addByte(0x01); // QDCOUNT=1
  b.addByte(0x00); b.addByte(0x00); // ANCOUNT
  b.addByte(0x00); b.addByte(0x00); // NSCOUNT
  b.addByte(0x00); b.addByte(0x00); // ARCOUNT
  // QNAME.
  for (final label in name.split('.')) {
    final bytes = label.codeUnits;
    if (bytes.length > 63) {
      throw ArgumentError('DNS label too long: $label');
    }
    b.addByte(bytes.length);
    b.add(bytes);
  }
  b.addByte(0); // root label
  // QTYPE=SRV(33), QCLASS=IN(1).
  b.addByte(0x00); b.addByte(0x21);
  b.addByte(0x00); b.addByte(0x01);
  return b.toBytes();
}

List<SrvRecord> _decodeResponse(Uint8List data, int expectedTxId) {
  if (data.length < 12) return const [];
  final id = (data[0] << 8) | data[1];
  if (id != expectedTxId) return const [];
  final flags = (data[2] << 8) | data[3];
  final rcode = flags & 0x0f;
  if (rcode != 0) return const []; // NOERROR only
  final qd = (data[4] << 8) | data[5];
  final an = (data[6] << 8) | data[7];
  var off = 12;
  // Skip questions.
  for (var i = 0; i < qd; i++) {
    off = _skipName(data, off);
    off += 4; // qtype + qclass
  }
  final out = <SrvRecord>[];
  for (var i = 0; i < an; i++) {
    off = _skipName(data, off);
    if (off + 10 > data.length) break;
    final rtype = (data[off] << 8) | data[off + 1];
    // class(2) at off+2..3 (ignored), ttl(4) at off+4..7.
    final ttl = (data[off + 4] << 24) |
        (data[off + 5] << 16) |
        (data[off + 6] << 8) |
        data[off + 7];
    final rdlength = (data[off + 8] << 8) | data[off + 9];
    final rdStart = off + 10;
    if (rdStart + rdlength > data.length) break;
    if (rtype == 33 && rdlength >= 7) {
      final priority = (data[rdStart] << 8) | data[rdStart + 1];
      final weight = (data[rdStart + 2] << 8) | data[rdStart + 3];
      final port = (data[rdStart + 4] << 8) | data[rdStart + 5];
      final target = _readName(data, rdStart + 6);
      // RFC 2782: a single "." target means "explicitly unavailable".
      // Our [_readName] returns the empty string for the bare root
      // label (single 0x00 byte) so check both.
      if (target.isNotEmpty && target != '.') {
        out.add(SrvRecord(
          priority: priority,
          weight: weight,
          port: port,
          target: target,
          ttl: ttl,
        ));
      }
    }
    off = rdStart + rdlength;
  }
  return out;
}

int _skipName(Uint8List data, int off) {
  while (off < data.length) {
    final len = data[off];
    if (len == 0) return off + 1;
    if ((len & 0xc0) == 0xc0) return off + 2; // compressed pointer
    off += 1 + len;
  }
  return off;
}

String _readName(Uint8List data, int off) {
  final buf = StringBuffer();
  var first = true;
  var jumped = false;
  var hops = 0;
  while (off < data.length && hops < 32) {
    final len = data[off];
    if (len == 0) {
      break;
    }
    if ((len & 0xc0) == 0xc0) {
      if (!jumped) jumped = true;
      final ptr = ((len & 0x3f) << 8) | data[off + 1];
      off = ptr;
      hops++;
      continue;
    }
    if (!first) buf.write('.');
    first = false;
    buf.write(String.fromCharCodes(data.sublist(off + 1, off + 1 + len)));
    off += 1 + len;
  }
  return buf.toString();
}
