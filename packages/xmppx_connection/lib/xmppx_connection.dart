/// Transport-agnostic XMPP stream state machine.
///
/// A [Connection] sits between a byte-oriented [Transport] and a
/// stanza-oriented consumer. It writes/reads the `<stream:stream>` envelope,
/// drives the open/online/closing/close lifecycle, and emits stanzas and
/// non-stanzas via an [Emitter].
library;

export 'src/transport.dart';
export 'src/connection.dart';
export 'src/stream_error.dart';
export 'src/loopback_transport.dart';
