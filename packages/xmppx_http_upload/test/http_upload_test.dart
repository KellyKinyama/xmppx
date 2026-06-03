// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:xmppx_http_upload/xmppx_http_upload.dart';

void main() {
  group('xmppx_http_upload C40 XEP-0363', () {
    late HttpUploadService svc;
    late HttpServer http;
    late String base;

    setUp(() async {
      final tmpService = HttpUploadService(
        host: 'upload.example.com',
        baseUrl: 'http://127.0.0.1:0', // patched after bind
        maxFileSize: 16 * 1024,
      );
      http = await serveHttpUpload(
        tmpService,
        host: '127.0.0.1',
        port: 0,
        path: '/upload',
      );
      base = 'http://127.0.0.1:${http.port}/upload';
      svc = HttpUploadService(
        host: 'upload.example.com',
        baseUrl: base,
        maxFileSize: 16 * 1024,
        store: tmpService.store, // share the in-memory store
      );
    });

    tearDown(() async {
      await http.close(force: true);
    });

    test('PUT then GET round-trips the bytes', () async {
      final slot = svc.requestSlot(
        filename: 'hello.txt',
        contentType: 'text/plain',
        size: 11,
        ownerBare: 'alice@example.com',
      );

      final put = await HttpClient().putUrl(Uri.parse(slot.putUrl));
      put.contentLength = 11;
      put.add(utf8.encode('hello world'));
      final putResp = await put.close();
      expect(putResp.statusCode, 201);

      final get = await HttpClient().getUrl(Uri.parse(slot.getUrl));
      final getResp = await get.close();
      expect(getResp.statusCode, 200);
      expect(getResp.headers.contentType?.mimeType, 'text/plain');
      final body = await getResp.transform(utf8.decoder).join();
      expect(body, 'hello world');
    });

    test('PUT with wrong size is rejected', () async {
      final slot = svc.requestSlot(
        filename: 'a.bin',
        contentType: 'application/octet-stream',
        size: 5,
        ownerBare: 'alice@example.com',
      );
      final put = await HttpClient().putUrl(Uri.parse(slot.putUrl));
      put.contentLength = 3;
      put.add([1, 2, 3]);
      final putResp = await put.close();
      expect(putResp.statusCode, HttpStatus.lengthRequired);
    });

    test('PUT with wrong filename in URL is rejected', () async {
      final slot = svc.requestSlot(
        filename: 'real.bin',
        contentType: 'application/octet-stream',
        size: 3,
        ownerBare: 'alice@example.com',
      );
      // Swap filename in the URL.
      final tampered = slot.putUrl.replaceAll('real.bin', 'evil.bin');
      final put = await HttpClient().putUrl(Uri.parse(tampered));
      put.contentLength = 3;
      put.add([1, 2, 3]);
      final putResp = await put.close();
      expect(putResp.statusCode, HttpStatus.forbidden);
    });

    test('GET unknown token returns 404', () async {
      final get = await HttpClient()
          .getUrl(Uri.parse('$base/nope/whatever.txt'));
      final resp = await get.close();
      expect(resp.statusCode, 404);
    });

    test('requestSlot throws file-too-large past maxFileSize', () {
      expect(
        () => svc.requestSlot(
          filename: 'big.bin',
          contentType: 'application/octet-stream',
          size: 17 * 1024,
          ownerBare: 'alice@example.com',
        ),
        throwsA(isA<HttpUploadFileTooLargeError>()),
      );
    });

    test('OPTIONS preflight returns 204 with CORS headers', () async {
      final sock = await Socket.connect('127.0.0.1', http.port);
      sock.write('OPTIONS /upload HTTP/1.1\r\n'
          'Host: 127.0.0.1\r\n'
          'Origin: https://example.com\r\n'
          'Access-Control-Request-Method: PUT\r\n'
          'Connection: close\r\n\r\n');
      final completer = Completer<String>();
      final buf = <int>[];
      sock.listen(
        buf.addAll,
        onDone: () => completer.complete(utf8.decode(buf, allowMalformed: true)),
      );
      final raw = await completer.future;
      expect(raw, contains('204'));
      expect(raw.toLowerCase(), contains('access-control-allow-origin'));
    });
  });
}
