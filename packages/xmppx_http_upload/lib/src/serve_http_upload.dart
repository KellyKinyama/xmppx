// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// HTTP listener for XEP-0363 PUT/GET. Binds (or reuses) a `dart:io`
// `HttpServer` and serves requests under `path/{token}/{filename}`:
//   * PUT: validates the reservation made by [HttpUploadService.requestSlot],
//     reads up to `Content-Length` bytes, commits the blob.
//   * GET: streams a previously committed blob with the original
//     Content-Type.
//
// CORS preflight (OPTIONS) is answered permissively so that browser
// XMPP clients (Converse.js et al.) can drive the upload directly.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'http_upload_service.dart';

/// Bind or attach an [HttpServer] that serves the PUT/GET endpoints for
/// [service]. Returns the bound [HttpServer]; the caller owns its
/// lifetime (call [HttpServer.close] to stop accepting).
///
/// * `path` is the URL prefix (without trailing slash). Requests outside
///   it return 404.
/// * `existing` reuses an already-bound `HttpServer` (e.g. one shared
///   with `serveBoshXmpp` / `serveWebSocketXmpp`); when provided,
///   `host`, `port`, and `securityContext` are ignored.
Future<HttpServer> serveHttpUpload(
  HttpUploadService service, {
  String host = '0.0.0.0',
  int port = 0,
  String path = '/upload',
  SecurityContext? securityContext,
  HttpServer? existing,
}) async {
  if (path.isEmpty || !path.startsWith('/') || path.endsWith('/')) {
    throw ArgumentError.value(path, 'path', 'must start with / and have no trailing /');
  }
  final http = existing ??
      (securityContext == null
          ? await HttpServer.bind(host, port)
          : await HttpServer.bindSecure(host, port, securityContext));
  http.listen((req) => _handle(req, service, path));
  return http;
}

Future<void> _handle(
    HttpRequest req, HttpUploadService service, String prefix) async {
  // Preflight + light CORS.
  if (req.method == 'OPTIONS') {
    _cors(req.response);
    req.response.statusCode = HttpStatus.noContent;
    await req.response.close();
    return;
  }
  final p = req.uri.path;
  if (!p.startsWith('$prefix/')) {
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
    return;
  }
  final rest = p.substring(prefix.length + 1); // strip leading "$prefix/"
  final slash = rest.indexOf('/');
  if (slash <= 0 || slash == rest.length - 1) {
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
    return;
  }
  final token = rest.substring(0, slash);
  final filenameEnc = rest.substring(slash + 1);
  final filename = Uri.decodeComponent(filenameEnc);

  if (req.method == 'PUT') {
    await _handlePut(req, service, token, filename);
    return;
  }
  if (req.method == 'GET' || req.method == 'HEAD') {
    await _handleGet(req, service, token, filename, head: req.method == 'HEAD');
    return;
  }
  req.response.statusCode = HttpStatus.methodNotAllowed;
  await req.response.close();
}

Future<void> _handlePut(
  HttpRequest req,
  HttpUploadService service,
  String token,
  String filename,
) async {
  _cors(req.response);
  final res = service.store.reservation(token);
  if (res == null || res.filename != filename) {
    req.response.statusCode = HttpStatus.forbidden;
    await req.response.close();
    return;
  }
  if (res.expiresAt.isBefore(DateTime.now())) {
    req.response.statusCode = HttpStatus.gone;
    await req.response.close();
    return;
  }
  final cl = req.contentLength;
  if (cl < 0 || cl != res.size) {
    req.response.statusCode = HttpStatus.lengthRequired;
    await req.response.close();
    return;
  }

  final buf = BytesBuilder(copy: false);
  var read = 0;
  try {
    await for (final chunk in req) {
      read += chunk.length;
      if (read > res.size) {
        req.response.statusCode = HttpStatus.requestEntityTooLarge;
        await req.response.close();
        return;
      }
      buf.add(chunk);
    }
  } catch (_) {
    req.response.statusCode = HttpStatus.badRequest;
    await req.response.close();
    return;
  }
  if (read != res.size) {
    req.response.statusCode = HttpStatus.badRequest;
    await req.response.close();
    return;
  }

  final ok = service.store.commit(token, buf.toBytes());
  if (!ok) {
    req.response.statusCode = HttpStatus.conflict;
    await req.response.close();
    return;
  }
  req.response.statusCode = HttpStatus.created;
  await req.response.close();
}

Future<void> _handleGet(
  HttpRequest req,
  HttpUploadService service,
  String token,
  String filename,
  {required bool head}) async {
  _cors(req.response);
  final blob = service.store.get(token);
  if (blob == null || blob.filename != filename) {
    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
    return;
  }
  req.response.statusCode = HttpStatus.ok;
  req.response.headers.contentType = ContentType.parse(blob.contentType);
  req.response.headers.contentLength = blob.size;
  req.response.headers.set(
    'Content-Disposition',
    'inline; filename="${blob.filename.replaceAll('"', '')}"',
  );
  if (!head) {
    req.response.add(Uint8List.fromList(blob.bytes));
  }
  await req.response.close();
}

void _cors(HttpResponse res) {
  res.headers.set('Access-Control-Allow-Origin', '*');
  res.headers.set('Access-Control-Allow-Methods', 'PUT, GET, HEAD, OPTIONS');
  res.headers.set('Access-Control-Allow-Headers', 'Content-Type, Content-Length');
  res.headers.set('Access-Control-Max-Age', '600');
}
