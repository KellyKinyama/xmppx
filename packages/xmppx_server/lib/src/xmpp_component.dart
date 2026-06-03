// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Minimal interface for a server component that lives on its own
// sub-domain (e.g. `upload.example.com`, `pubsub.example.com`). The
// server routes stanzas addressed to [host] to [dispatch] and answers
// disco#info on [host] with [discoInfoQuery].
//
// Implementations live in their own packages (xmppx_http_upload, etc.)
// and do not depend on xmppx_server beyond this contract.

import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_xml/xmppx_xml.dart' show Element;

abstract class XmppComponent {
  /// The sub-domain JID this component answers on.
  String get host;

  /// Handle a stanza addressed to [host] (or to a JID below it). Return
  /// `true` if the stanza was consumed — the server will NOT route it
  /// further nor emit a `<service-unavailable/>` error.
  bool dispatch(
    Element stanza,
    JID from,
    void Function(JID to, Element stanza) deliver,
  );

  /// Disco#info `<query>` body the server returns for IQs of type
  /// `get` addressed to [host]. Should include the component identity,
  /// the supported feature namespaces, and any XEP-0128 data forms.
  Element discoInfoQuery();
}
