// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

import 'package:xmppx_xml/xmppx_xml.dart' show Element;

/// One XEP-0357 push registration: an `(appServer, node)` pair that the
/// user enabled with `<enable xmlns='urn:xmpp:push:0' jid=.. node=..>`,
/// plus the optional `<x xmlns='jabber:x:data'>` form the user attached
/// (verbatim publish-options that must be echoed back inside `<pubsub/>`
/// whenever this registration is delivered).
class PushRegistration {
  PushRegistration({
    required this.userBare,
    required this.appServer,
    required this.node,
    this.publishOptions,
  });

  final String userBare;
  final String appServer;
  final String node;

  /// Verbatim copy of the `<x xmlns='jabber:x:data' type='submit'>`
  /// child of `<enable/>`, if any. Cloned on read so callers may mutate.
  final Element? publishOptions;

  @override
  String toString() =>
      'PushRegistration($userBare → $appServer #$node'
      '${publishOptions == null ? '' : ' +opts'})';
}
