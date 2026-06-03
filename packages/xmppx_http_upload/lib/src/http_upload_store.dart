// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Blob + slot-metadata store for XEP-0363 HTTP File Upload. The default
// in-memory variant keeps everything in process; SQLite / filesystem
// backends can implement the same interface.

import 'dart:typed_data';

/// A stored upload: raw bytes plus the metadata the GET handler needs.
class HttpUploadBlob {
  HttpUploadBlob({
    required this.filename,
    required this.contentType,
    required this.bytes,
    required this.ownerBare,
    required this.expiresAt,
  });

  final String filename;
  final String contentType;
  final Uint8List bytes;
  final String ownerBare;
  final DateTime expiresAt;

  int get size => bytes.length;
}

/// Slot-metadata bookkeeping for a slot that has been issued but whose
/// bytes have not yet been PUT.
class _PendingSlot {
  _PendingSlot({
    required this.filename,
    required this.contentType,
    required this.size,
    required this.ownerBare,
    required this.expiresAt,
  });

  final String filename;
  final String contentType;
  final int size;
  final String ownerBare;
  final DateTime expiresAt;
}

abstract class HttpUploadStore {
  /// Reserve [token] for a pending upload. Subsequent PUT bytes must
  /// match exactly [size] and use the same [filename] / [contentType].
  void reserve({
    required String token,
    required String filename,
    required String contentType,
    required int size,
    required String ownerBare,
    required DateTime expiresAt,
  });

  /// Commit the PUT'd [bytes] under [token]. Returns false if no
  /// matching reservation exists or if the size differs.
  bool commit(String token, Uint8List bytes);

  /// Look up a committed blob.
  HttpUploadBlob? get(String token);

  /// Look up reservation metadata (for the PUT handler to validate
  /// `Content-Length` / Content-Type before reading the body).
  ({String filename, String contentType, int size, String ownerBare, DateTime expiresAt})?
      reservation(String token);

  /// Drop expired reservations + blobs. Call periodically.
  int gc(DateTime now);

  factory HttpUploadStore.inMemory() = _InMemoryHttpUploadStore;
}

class _InMemoryHttpUploadStore implements HttpUploadStore {
  final Map<String, _PendingSlot> _pending = {};
  final Map<String, HttpUploadBlob> _blobs = {};

  @override
  void reserve({
    required String token,
    required String filename,
    required String contentType,
    required int size,
    required String ownerBare,
    required DateTime expiresAt,
  }) {
    _pending[token] = _PendingSlot(
      filename: filename,
      contentType: contentType,
      size: size,
      ownerBare: ownerBare,
      expiresAt: expiresAt,
    );
  }

  @override
  bool commit(String token, Uint8List bytes) {
    final p = _pending.remove(token);
    if (p == null) return false;
    if (bytes.length != p.size) return false;
    _blobs[token] = HttpUploadBlob(
      filename: p.filename,
      contentType: p.contentType,
      bytes: bytes,
      ownerBare: p.ownerBare,
      expiresAt: p.expiresAt,
    );
    return true;
  }

  @override
  HttpUploadBlob? get(String token) => _blobs[token];

  @override
  ({String filename, String contentType, int size, String ownerBare, DateTime expiresAt})?
      reservation(String token) {
    final p = _pending[token];
    if (p == null) return null;
    return (
      filename: p.filename,
      contentType: p.contentType,
      size: p.size,
      ownerBare: p.ownerBare,
      expiresAt: p.expiresAt,
    );
  }

  @override
  int gc(DateTime now) {
    var n = 0;
    _pending.removeWhere((_, p) {
      if (p.expiresAt.isBefore(now)) {
        n++;
        return true;
      }
      return false;
    });
    _blobs.removeWhere((_, b) {
      if (b.expiresAt.isBefore(now)) {
        n++;
        return true;
      }
      return false;
    });
    return n;
  }
}
