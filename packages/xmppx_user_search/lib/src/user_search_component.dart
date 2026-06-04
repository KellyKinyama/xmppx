// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// XEP-0055 Jabber Search component.
//
// Wires into xmppx_server via `Server(components: [...])`. The server
// routes IQs addressed to [host] to [dispatch]; we answer:
//
//   * disco#info with identity directory/user + features
//     jabber:iq:search and jabber:x:data,
//   * `iq type='get'` with `<query xmlns='jabber:iq:search'/>`
//     returning the field set (instructions + first / last / nick /
//     email + an x:data form mirror per XEP-0055 §3),
//   * `iq type='set'` with the same query containing either legacy
//     `<first>/<last>/<nick>/<email>` children OR an x:data submit
//     form, returning a result with one `<item jid=''>` per hit
//     (legacy: bare child elements; x:data: `<reported>` + `<item>`
//     of `<field>` per XEP-0004 §3.4).
//
// Matching is case-insensitive substring. Multiple non-empty fields
// are ANDed. A request with no non-empty fields returns every entry
// (capped by [maxResults]).

import 'package:xmppx_jid/xmppx_jid.dart' show JID;
import 'package:xmppx_server/xmppx_server.dart' show XmppComponent;
import 'package:xmppx_xml/xmppx_xml.dart' show Element;

import 'user_search_directory.dart';

const String _nsSearch = 'jabber:iq:search';
const String _nsXData = 'jabber:x:data';
const String _nsDiscoInfo = 'http://jabber.org/protocol/disco#info';
const String _nsStanzas = 'urn:ietf:params:xml:ns:xmpp-stanzas';

const String _kFormType = 'jabber:iq:search';

class UserSearchComponent implements XmppComponent {
  UserSearchComponent({
    required this.host,
    required this.directory,
    this.instructions =
        'Fill in one or more of the fields below to search for matching '
        'users. Empty fields are ignored; matches are case-insensitive '
        'substrings.',
    this.maxResults = 100,
    this.identityName = 'User Search',
  });

  @override
  final String host;

  final UserSearchDirectory directory;
  final String instructions;
  final int maxResults;
  final String identityName;

  @override
  Element discoInfoQuery() {
    final q = Element('query', {'xmlns': _nsDiscoInfo});
    q.c('identity', {
      'category': 'directory',
      'type': 'user',
      'name': identityName,
    });
    q.c('feature', {'var': _nsSearch});
    q.c('feature', {'var': _nsXData});
    return q;
  }

  @override
  bool dispatch(
    Element stanza,
    JID from,
    void Function(JID to, Element stanza) deliver,
  ) {
    if (stanza.name != 'iq') return false;
    final type = stanza.attrs['type'];
    final id = stanza.attrs['id'] ?? '';
    final query = stanza.getChild('query', _nsSearch);
    if (query == null) return false;

    if (type == 'get') {
      deliver(from, _resultIq(from, id, _formFieldList()));
      return true;
    }
    if (type == 'set') {
      final xform = query.getChild('x', _nsXData);
      try {
        final result = xform != null
            ? _runXDataQuery(xform)
            : _runLegacyQuery(query);
        deliver(from, _resultIq(from, id, result));
      } on _BadRequest catch (e) {
        deliver(from, _errorIq(from, id, 'bad-request', e.message));
      }
      return true;
    }
    deliver(from, _errorIq(from, id, 'bad-request', 'unsupported iq type'));
    return true;
  }

  // ------------------------------------------------------------------
  // Result builders

  Element _resultIq(JID to, String id, Element query) {
    final iq = Element('iq', {
      'from': host,
      'to': to.toString(),
      'id': id,
      'type': 'result',
    });
    iq.children.add(query);
    return iq;
  }

  Element _errorIq(JID to, String id, String condition, String text) {
    final iq = Element('iq', {
      'from': host,
      'to': to.toString(),
      'id': id,
      'type': 'error',
    });
    final err = iq.c('error', {'type': 'modify'});
    err.c(condition, {'xmlns': _nsStanzas});
    err.c('text', {'xmlns': _nsStanzas}).t(text);
    return iq;
  }

  /// The "what can I search by?" response — legacy fields + x:data
  /// form mirror per XEP-0055 §3.
  Element _formFieldList() {
    final q = Element('query', {'xmlns': _nsSearch});
    q.c('instructions').t(instructions);
    for (final f in UserSearchField.defaults) {
      q.c(f);
    }
    final form = q.c('x', {'xmlns': _nsXData, 'type': 'form'});
    form.c('title').t('User Search');
    form.c('instructions').t(instructions);
    form
        .c('field', {'type': 'hidden', 'var': 'FORM_TYPE'})
        .c('value')
        .t(_kFormType);
    for (final f in UserSearchField.defaults) {
      form.c('field', {
        'type': 'text-single',
        'var': f,
        'label': _labelFor(f),
      });
    }
    return q;
  }

  String _labelFor(String field) => switch (field) {
        UserSearchField.first => 'First name',
        UserSearchField.last => 'Last name',
        UserSearchField.nick => 'Nickname',
        UserSearchField.email => 'Email',
        _ => field,
      };

  // ------------------------------------------------------------------
  // Legacy query

  Element _runLegacyQuery(Element query) {
    final criteria = <String, String>{};
    for (final f in UserSearchField.defaults) {
      final v = query.getChildText(f);
      if (v != null && v.trim().isNotEmpty) criteria[f] = v.trim();
    }
    final hits = _match(criteria);
    final q = Element('query', {'xmlns': _nsSearch});
    for (final h in hits) {
      final item = q.c('item', {'jid': h.jid});
      for (final f in UserSearchField.defaults) {
        final v = h.field(f);
        if (v != null) item.c(f).t(v);
      }
    }
    return q;
  }

  // ------------------------------------------------------------------
  // x:data query

  Element _runXDataQuery(Element xform) {
    if (xform.attrs['type'] != 'submit') {
      throw _BadRequest('x:data form must be type="submit"');
    }
    final criteria = <String, String>{};
    for (final f in xform.getChildren('field')) {
      final name = f.attrs['var'];
      if (name == null || name == 'FORM_TYPE') continue;
      final value = f.getChildText('value');
      if (value != null && value.trim().isNotEmpty) {
        criteria[name] = value.trim();
      }
    }
    final hits = _match(criteria);
    final q = Element('query', {'xmlns': _nsSearch});
    final result = q.c('x', {'xmlns': _nsXData, 'type': 'result'});
    result
        .c('field', {'type': 'hidden', 'var': 'FORM_TYPE'})
        .c('value')
        .t(_kFormType);
    final reported = result.c('reported');
    reported.c('field', {'type': 'jid-single', 'var': 'jid', 'label': 'JID'});
    for (final f in UserSearchField.defaults) {
      reported.c('field', {
        'type': 'text-single',
        'var': f,
        'label': _labelFor(f),
      });
    }
    for (final h in hits) {
      final item = result.c('item');
      item.c('field', {'var': 'jid'}).c('value').t(h.jid);
      for (final f in UserSearchField.defaults) {
        final v = h.field(f) ?? '';
        item.c('field', {'var': f}).c('value').t(v);
      }
    }
    return q;
  }

  // ------------------------------------------------------------------
  // Matching

  List<UserSearchHit> _match(Map<String, String> criteria) {
    final lowered = {
      for (final e in criteria.entries) e.key: e.value.toLowerCase(),
    };
    final out = <UserSearchHit>[];
    for (final hit in directory.all()) {
      var ok = true;
      for (final entry in lowered.entries) {
        final got = (hit.field(entry.key) ?? '').toLowerCase();
        if (!got.contains(entry.value)) {
          ok = false;
          break;
        }
      }
      if (ok) {
        out.add(hit);
        if (out.length >= maxResults) break;
      }
    }
    return out;
  }
}

class _BadRequest implements Exception {
  _BadRequest(this.message);
  final String message;
}
