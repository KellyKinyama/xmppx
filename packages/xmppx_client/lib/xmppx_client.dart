/// High-level XMPP client facade.
///
/// Wires Connection + Middleware + IqCaller/Callee + StreamFeatures + SASL
/// + resource binding + (legacy) session establishment together. PLAIN is
/// the only mechanism registered by default; richer mechanisms ship in
/// their own packages and can be added via [Client.saslFactory].
library;

export 'src/client.dart';
