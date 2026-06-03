/// Node-style EventEmitter + a few Future helpers used throughout the
/// xmpp.js port. We deliberately keep the JS-like shape so call sites
/// translate 1:1; thin Dart-Stream wrappers can be layered on top.
library;

export 'src/emitter.dart';
export 'src/timeout.dart';
export 'src/promise.dart';
export 'src/procedure.dart';
