// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// XEP-0363 HTTP File Upload service: a server-side component that
// listens on a sub-domain (typically `upload.<server-domain>`) and
// answers `<iq type='get'><request xmlns='urn:xmpp:http:upload:0'
// filename size content-type/></iq>` with a `<slot>` containing one
// PUT URL and one GET URL.
//
// The actual PUT/GET bytes are served by [serveHttpUpload] over a
// stand-alone `dart:io` `HttpServer`. The two pieces share a single
// [HttpUploadStore].

import 'dart:convert';
import 'dart:math';

import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_server/xmppx_server.dart' show XmppComponent;
import 'package:xmppx_xml/xmppx_xml.dart' show Element;

import 'http_upload_store.dart';

const String _nsHttpUpload = 'urn:xmpp:http:upload:0';
const String _nsErrors = 'urn:ietf:params:xml:ns:xmpp-stanzas';
const String _nsXData = 'jabber:x:data';
const String _nsDiscoInfo = 'http://jabber.org/protocol/disco#info';

/// A successfully issued upload slot.
class HttpUploadSlot {
  HttpUploadSlot({
    required this.token,
    required this.putUrl,
    required this.getUrl,
  });

  final String token;
  final String putUrl;
  final String getUrl;
}

class HttpUploadService implements XmppComponent {
  HttpUploadService({
    required this.host,
    required this.baseUrl,
    required this.maxFileSize,
    HttpUploadStore? store,
    this.slotTtl = const Duration(hours: 1),
    Random? rng,
  })  : store = store ?? HttpUploadStore.inMemory(),
        _rng = rng ?? Random.secure() {
    if (baseUrl.endsWith('/')) {
      throw ArgumentError.value(baseUrl, 'baseUrl', 'must not end with /');
    }
  }

  /// Sub-domain JID this component answers on (e.g. `upload.example.com`).
  final String host;

  /// Public URL prefix that the PUT/GET endpoints are reachable at,
  /// e.g. `https://upload.example.com:5443`. The full PUT/GET URL is
  /// `${baseUrl}/${token}/${pctEncoded(filename)}`.
  final String baseUrl;

  /// Maximum bytes accepted for a single upload (advertised in
  /// disco#info via XEP-0128 data form).
  final int maxFileSize;

  /// Pending-slot + committed-blob storage.
  final HttpUploadStore store;

  /// How long a slot may stay un-PUT'd before [HttpUploadStore.gc]
  /// reclaims it; also how long committed blobs survive.
  final Duration slotTtl;

  final Random _rng;

  /// Issue a slot. Throws [HttpUploadFileTooLargeError] when
  /// [size] > [maxFileSize].
  HttpUploadSlot requestSlot({
    required String filename,
    required String contentType,
    required int size,
    required String ownerBare,
    DateTime? now,
  }) {
    if (size <= 0) {
      throw HttpUploadBadRequestError('size must be positive');
    }
    if (size > maxFileSize) {
      throw HttpUploadFileTooLargeError(size, maxFileSize);
    }
    final token = _mintToken();
    final expiresAt = (now ?? DateTime.now()).add(slotTtl);
    store.reserve(
      token: token,
      filename: filename,
      contentType: contentType,
      size: size,
      ownerBare: ownerBare,
      expiresAt: expiresAt,
    );
    final encoded = Uri.encodeComponent(filename);
    final url = '$baseUrl/$token/$encoded';
    return HttpUploadSlot(token: token, putUrl: url, getUrl: url);
  }

  /// Mirror of [MucService.dispatch] (`return true` if the stanza was
  /// handled — caller must not error-out or further route it).
  @override
  bool dispatch(
    Element stanza,
    JID from,
    void Function(JID, Element) deliver,
  ) {
    if (stanza.name != 'iq') return false;
    final type = stanza.attrs['type'];
    if (type != 'get') return false;
    final req = stanza.getChild('request', _nsHttpUpload);
    if (req == null) return false;
    final id = stanza.attrs['id'] ?? '';

    final filename = req.attrs['filename'];
    final sizeStr = req.attrs['size'];
    final contentType = req.attrs['content-type'] ?? 'application/octet-stream';
    if (filename == null || filename.isEmpty || sizeStr == null) {
      deliver(from, _badRequest(from, id, 'filename + size required'));
      return true;
    }
    final size = int.tryParse(sizeStr);
    if (size == null) {
      deliver(from, _badRequest(from, id, 'size not an integer'));
      return true;
    }

    try {
      final slot = requestSlot(
        filename: filename,
        contentType: contentType,
        size: size,
        ownerBare: from.bare().toString(),
      );
      final reply = Element('iq', {
        'from': host,
        'to': from.toString(),
        'id': id,
        'type': 'result',
      });
      final slotEl = reply.c('slot', {'xmlns': _nsHttpUpload});
      slotEl.c('put', {'url': slot.putUrl});
      slotEl.c('get', {'url': slot.getUrl});
      deliver(from, reply);
    } on HttpUploadFileTooLargeError catch (e) {
      deliver(from, _fileTooLarge(from, id, e.maxFileSize));
    } on HttpUploadBadRequestError catch (e) {
      deliver(from, _badRequest(from, id, e.message));
    }
    return true;
  }

  /// disco#info reply payload (the `<query xmlns='disco#info'>` body)
  /// to advertise for IQs addressed to [host]. Includes the
  /// `urn:xmpp:http:upload:0` feature and a XEP-0128 data form with
  /// `max-file-size`.
  @override
  Element discoInfoQuery() {
    final q = Element('query', {'xmlns': _nsDiscoInfo});
    q.c('identity', {
      'category': 'store',
      'type': 'file',
      'name': 'HTTP File Upload',
    });
    q.c('feature', {'var': _nsHttpUpload});
    final form = q.c('x', {'xmlns': _nsXData, 'type': 'result'});
    form.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
        .c('value')
        .t(_nsHttpUpload);
    form.c('field', {'var': 'max-file-size'}).c('value').t('$maxFileSize');
    return q;
  }

  String _mintToken() {
    final bytes = List<int>.generate(24, (_) => _rng.nextInt(256));
    return base64Url.encode(bytes).replaceAll('=', '');
  }

  Element _badRequest(JID to, String id, String text) =>
      _errorReply(to, id, 'modify', 'bad-request', text);

  Element _fileTooLarge(JID to, String id, int max) {
    final iq = Element('iq', {
      'from': host,
      'to': to.toString(),
      'id': id,
      'type': 'error',
    });
    final err = iq.c('error', {'type': 'modify'});
    err.c('not-acceptable', {'xmlns': _nsErrors});
    err.c('file-too-large', {'xmlns': _nsHttpUpload})
        .c('max-file-size')
        .t('$max');
    return iq;
  }

  Element _errorReply(
      JID to, String id, String errType, String condition, String text) {
    final iq = Element('iq', {
      'from': host,
      'to': to.toString(),
      'id': id,
      'type': 'error',
    });
    final err = iq.c('error', {'type': errType});
    err.c(condition, {'xmlns': _nsErrors});
    err.c('text', {'xmlns': _nsErrors}).t(text);
    return iq;
  }
}

class HttpUploadFileTooLargeError implements Exception {
  HttpUploadFileTooLargeError(this.requestedSize, this.maxFileSize);
  final int requestedSize;
  final int maxFileSize;
  @override
  String toString() =>
      'file-too-large: $requestedSize > $maxFileSize';
}

class HttpUploadBadRequestError implements Exception {
  HttpUploadBadRequestError(this.message);
  final String message;
  @override
  String toString() => 'bad-request: $message';
}
