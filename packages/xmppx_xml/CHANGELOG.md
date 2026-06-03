## 0.0.1

- Initial release. Streaming XMPP XML primitives: `Element` (ltx-shaped
  in-memory tree with `c` / `t` / `getChild` / `getNS` / `isA`),
  attribute / text serializer with proper escaping, and a chunked SAX
  parser that handles cross-chunk token boundaries.
