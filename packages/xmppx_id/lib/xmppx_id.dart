library;

import 'dart:math';

final Random _rng = Random.secure();
const String _alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

/// Generate a 10-character random id, base36-ish.
///
/// Compatible in spirit with xmpp.js's `Math.random().toString(36).slice(2,12)`
/// but uses a CSPRNG, which is what a server needs.
String stanzaId([int length = 10]) {
  final b = StringBuffer();
  for (var i = 0; i < length; i++) {
    b.writeCharCode(_alphabet.codeUnitAt(_rng.nextInt(_alphabet.length)));
  }
  return b.toString();
}
