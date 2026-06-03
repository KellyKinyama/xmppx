// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// XEP-0156 "Discovering Alternative XMPP Connection Methods" — minimal
// client-side helper that fetches `/.well-known/host-meta.json` on the
// given domain over HTTPS and extracts the XEP-0467 QUIC endpoint
// (link rel `urn:xmpp:alt-connections:quic`).
//
// Returns `null` if the document is missing, malformed, or no quic
// link is advertised. Does NOT perform DNS SVCB or XML host-meta
// fallback — both are deliberately out of scope for the quick-win
// shipment; revisit if a peer in the wild only exposes XML.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Resolved XEP-0467 QUIC endpoint for a domain.
class QuicEndpoint {
  const QuicEndpoint({required this.host, required this.port});
  final String host;
  final int port;

  @override
  String toString() => 'QuicEndpoint($host:$port)';
}

/// Best-effort XEP-0156 host-meta.json lookup. Returns the first
/// `urn:xmpp:alt-connections:quic` link parsed as a `udp://host:port`
/// or `quic://host:port` URI. Accepts a bare `host:port` href as well.
///
/// [httpsPort] lets tests point at a fixture HTTPS server.
/// [client] lets tests inject an `HttpClient` with `badCertificateCallback`
/// pre-armed; production callers should pass a vanilla `HttpClient()`.
Future<QuicEndpoint?> discoverQuicEndpoint(
  String domain, {
  int httpsPort = 443,
  HttpClient? client,
}) async {
  final http = client ?? HttpClient();
  final ownsClient = client == null;
  try {
    final uri = Uri(
      scheme: 'https',
      host: domain,
      port: httpsPort,
      path: '/.well-known/host-meta.json',
    );
    final req = await http.getUrl(uri);
    final resp = await req.close();
    if (resp.statusCode != 200) return null;
    final body = await resp.transform(utf8.decoder).join();
    final doc = jsonDecode(body);
    if (doc is! Map) return null;
    final links = doc['links'];
    if (links is! List) return null;
    for (final link in links) {
      if (link is! Map) continue;
      if (link['rel'] != 'urn:xmpp:alt-connections:quic') continue;
      final href = link['href'];
      if (href is! String) continue;
      final parsed = _parseQuicHref(href, fallbackHost: domain);
      if (parsed != null) return parsed;
    }
    return null;
  } on SocketException {
    return null;
  } on HandshakeException {
    return null;
  } on FormatException {
    return null;
  } finally {
    if (ownsClient) http.close(force: true);
  }
}

QuicEndpoint? _parseQuicHref(String href, {required String fallbackHost}) {
  // Try full URI first: udp://host:port, quic://host:port, https://host:port.
  final uri = Uri.tryParse(href);
  if (uri != null && uri.host.isNotEmpty && uri.hasPort) {
    return QuicEndpoint(host: uri.host, port: uri.port);
  }
  // Bare `host:port`.
  final colon = href.lastIndexOf(':');
  if (colon > 0 && colon < href.length - 1) {
    final port = int.tryParse(href.substring(colon + 1));
    if (port != null) {
      final host = href.substring(0, colon);
      return QuicEndpoint(
        host: host.isEmpty ? fallbackHost : host,
        port: port,
      );
    }
  }
  // Bare port number.
  final bare = int.tryParse(href);
  if (bare != null) {
    return QuicEndpoint(host: fallbackHost, port: bare);
  }
  return null;
}
