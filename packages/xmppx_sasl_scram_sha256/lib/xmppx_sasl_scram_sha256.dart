/// SCRAM-SHA-256 SASL mechanism (RFC 7677).
///
/// Thin re-export of the generic `ScramMechanism` machinery in
/// `xmppx_sasl_scram_sha1`, exposing just the SHA-256 client mechanism
/// and registration helper so callers can opt into SHA-256 without
/// pulling in SHA-1 symbols.
library;

export 'package:xmppx_sasl_scram_sha1/xmppx_sasl_scram_sha1.dart'
    show ScramSha256Mechanism, registerScramSha256, scramSha256Algo;
