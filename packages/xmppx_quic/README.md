## xmppx_quic

XEP-0467 XMPP-over-QUIC transport for `xmppx`.

**Status: C39a — in-process scaffold.** Drives a full QUIC TLS 1.3
handshake between two in-memory `Connection`s with ALPN `xmpp-client`
and exposes a single bidi stream for raw XMPP bytes. UDP socket
integration (C39b) and `xmppx_server` listener (C39c) follow.

Depends on a git ref of [dart-quiche](https://github.com/KellyKinyama/dart-quiche)
because it is not yet on pub.dev; that's why this package has
`publish_to: none` and lives outside the workspace.
