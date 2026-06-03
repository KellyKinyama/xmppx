/// High-level XMPP client facade.
///
/// Wires Connection + Middleware + IqCaller/Callee + StreamFeatures + SASL
/// + resource binding + (legacy) session establishment together. PLAIN is
/// the only mechanism registered by default; richer mechanisms ship in
/// their own packages and can be added via [Client.saslFactory].
library;

export 'package:xmppx_connection/xmppx_connection.dart' show StreamError;

export 'src/client.dart';
