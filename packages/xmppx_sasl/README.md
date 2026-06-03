# xmppx_sasl

SASL framework, mechanism registry and `<stream:features>` installer
for xmppx. Includes the RFC 6120 §6.4.2 empty-response fix
(`<response>=</response>` for zero-length initial responses).

Plug a mechanism with `xmppx_sasl_plain`, `xmppx_sasl_scram_sha1`,
`xmppx_sasl_scram_sha256`, or `xmppx_sasl_anonymous`.

## License

ISC — see [LICENSE](LICENSE). Originally @xmpp/sasl, ported to Dart by the xmppx authors.
