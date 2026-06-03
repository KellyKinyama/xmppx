// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.

import 'package:xmppx_jid/xmppx_jid.dart' show JID, parseJid;
import 'package:xmppx_server/xmppx_server.dart' show Server;
import 'package:xmppx_xml/xmppx_xml.dart' show Element;

import 'push_namespaces.dart';
import 'push_registration.dart';
import 'push_store.dart';

const String _nsPubsub = 'http://jabber.org/protocol/pubsub';
const String _nsXData = 'jabber:x:data';

/// XEP-0357 Push Notifications manager. Plugs into a [Server] via two
/// hooks: handles `<enable/>` and `<disable/>` IQs addressed to the
/// server, and fans out push-summary notification stanzas to each
/// registered app-server when a chat/normal message lands in the
/// recipient's offline queue.
class PushManager {
  PushManager({PushStore? store, this.bodyPreviewMaxChars})
      : store = store ?? PushStore.inMemory();

  final PushStore store;

  /// If non-null, the `last-message-body` field is truncated to this
  /// many characters. If null (default), the body is included in full.
  /// Set to `0` to omit the body entirely (privacy mode).
  final int? bodyPreviewMaxChars;

  Server? _server;

  /// Attach to [server]. Wires `onOfflineMessage` and `extraServerIq`.
  /// Throws if either hook is already set by another component.
  void attach(Server server) {
    if (server.onOfflineMessage != null) {
      throw StateError('Server.onOfflineMessage already set');
    }
    if (server.extraServerIq != null) {
      throw StateError('Server.extraServerIq already set');
    }
    _server = server;
    server.onOfflineMessage = _onOfflineMessage;
    server.extraServerIq = _onServerIq;
  }

  // -- IQ handler -----------------------------------------------------------

  bool _onServerIq(JID from, String id, Element iq, String type) {
    if (type != 'set') return false;
    final enable = iq.getChild('enable', nsPush0);
    if (enable != null) {
      _applyEnable(from, id, enable);
      return true;
    }
    final disable = iq.getChild('disable', nsPush0);
    if (disable != null) {
      _applyDisable(from, id, disable);
      return true;
    }
    return false;
  }

  void _applyEnable(JID from, String id, Element enable) {
    final svc = enable.attrs['jid'];
    final node = enable.attrs['node'];
    if (svc == null || svc.isEmpty || node == null || node.isEmpty) {
      _replyError(from, id, 'modify', 'bad-request');
      return;
    }
    final opts = enable.getChild('x', _nsXData);
    store.put(PushRegistration(
      userBare: from.bare().toString(),
      appServer: svc,
      node: node,
      publishOptions: opts,
    ));
    _replyResult(from, id);
  }

  void _applyDisable(JID from, String id, Element disable) {
    final svc = disable.attrs['jid'];
    final node = disable.attrs['node'];
    if (svc == null || svc.isEmpty) {
      _replyError(from, id, 'modify', 'bad-request');
      return;
    }
    store.remove(
      userBare: from.bare().toString(),
      appServer: svc,
      node: node,
    );
    _replyResult(from, id);
  }

  void _replyResult(JID to, String id) {
    final s = _server!;
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'to': to.toString(),
      'from': s.domain,
    });
    s.inject(iq, parseJid(s.domain));
  }

  void _replyError(JID to, String id, String etype, String condition) {
    final s = _server!;
    final iq = Element('iq', {
      'type': 'error',
      'id': id,
      'to': to.toString(),
      'from': s.domain,
    });
    final err = iq.c('error', {'type': etype});
    err.c(condition, {'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas'});
    s.inject(iq, parseJid(s.domain));
  }

  // -- offline-message fan-out ---------------------------------------------

  void _onOfflineMessage(String userBare, Element stanza) {
    final regs = store.listFor(userBare);
    if (regs.isEmpty) return;
    final from = stanza.attrs['from'];
    final body = stanza.getChildText('body') ?? '';
    final s = _server!;
    for (final r in regs) {
      final msg = _buildNotification(
        appServer: r.appServer,
        userBare: userBare,
        node: r.node,
        publishOptions: r.publishOptions,
        lastSender: from,
        lastBody: body,
      );
      s.inject(msg, parseJid(userBare));
    }
  }

  Element _buildNotification({
    required String appServer,
    required String userBare,
    required String node,
    required Element? publishOptions,
    required String? lastSender,
    required String lastBody,
  }) {
    final msg = Element('message', {
      'to': appServer,
      'from': userBare,
    });
    final pubsub = msg.c('pubsub', {'xmlns': _nsPubsub});
    final publish = pubsub.c('publish', {'node': node});
    final item = publish.c('item');
    final notif = item.c('notification', {'xmlns': nsPush0});
    final x = notif.c('x', {'xmlns': _nsXData, 'type': 'submit'});
    _addField(x, 'FORM_TYPE', pushSummaryFormType, hidden: true);
    _addField(x, 'message-count', '1');
    if (lastSender != null) _addField(x, 'last-message-sender', lastSender);
    final limit = bodyPreviewMaxChars;
    if (limit == null) {
      _addField(x, 'last-message-body', lastBody);
    } else if (limit > 0) {
      final preview =
          lastBody.length > limit ? lastBody.substring(0, limit) : lastBody;
      _addField(x, 'last-message-body', preview);
    }
    if (publishOptions != null) {
      final po = pubsub.c('publish-options');
      po.appendChild(_cloneElement(publishOptions));
    }
    return msg;
  }

  void _addField(
    Element x,
    String varName,
    String value, {
    bool hidden = false,
  }) {
    final f = x.c('field', {
      'var': varName,
      if (hidden) 'type': 'hidden',
    });
    f.c('value').t(value);
  }

  Element _cloneElement(Element src) {
    final out = Element(src.name, Map.of(src.attrs));
    for (final c in src.children) {
      if (c is Element) {
        out.appendChild(_cloneElement(c));
      } else if (c is String) {
        out.t(c);
      }
    }
    return out;
  }
}
