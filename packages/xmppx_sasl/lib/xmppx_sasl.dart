/// SASL stream feature for xmppx.
///
/// Only the PLAIN mechanism ships in this initial port; SCRAM / channel
/// binding / Bearer / etc. will follow once we need them.
library;

export 'src/mechanism.dart';
export 'src/factory.dart';
export 'src/credentials.dart';
export 'src/sasl_error.dart';
export 'src/sasl.dart';
export 'src/entity.dart';
