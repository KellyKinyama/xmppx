// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Pluggable directory backend for [UserSearchComponent]. The default
// [VCardDirectory] enumerates accounts via a [UserStore] and reads
// XEP-0054 vCards via a [VCardStore]; alternative deployments (LDAP,
// SQL, etc.) supply their own [UserSearchDirectory].

import 'package:xmppx_server/xmppx_server.dart' show UserStore, VCardStore;
import 'package:xmppx_xml/xmppx_xml.dart' show Element;

/// Canonical search-form field names (legacy XEP-0055 §2.1). Backends
/// are encouraged to populate as many of these as they have data for;
/// callers see only fields the component is configured to expose.
abstract class UserSearchField {
  static const String first = 'first';
  static const String last = 'last';
  static const String nick = 'nick';
  static const String email = 'email';

  static const List<String> defaults = [first, last, nick, email];
}

/// A single search hit. `jid` is required (XEP-0055 §2.4); the rest are
/// echoed back in `<item>` children for display.
class UserSearchHit {
  const UserSearchHit({
    required this.jid,
    this.first = '',
    this.last = '',
    this.nick = '',
    this.email = '',
  });

  final String jid;
  final String first;
  final String last;
  final String nick;
  final String email;

  String? field(String name) {
    final v = switch (name) {
      UserSearchField.first => first,
      UserSearchField.last => last,
      UserSearchField.nick => nick,
      UserSearchField.email => email,
      _ => null,
    };
    return (v == null || v.isEmpty) ? null : v;
  }
}

/// Directory backend interface. Implementations enumerate users and
/// project them into [UserSearchHit]s; [UserSearchComponent] performs
/// the field-level matching.
abstract class UserSearchDirectory {
  /// Return every searchable hit. Called once per search query; small
  /// deployments are expected to return everything, larger ones should
  /// pre-filter or cap as appropriate. The component applies the
  /// per-request [UserSearchComponent.maxResults] cap on top.
  Iterable<UserSearchHit> all();
}

/// Default directory backend: enumerates users via [UserStore] and
/// extracts display fields from XEP-0054 vCards stored in [VCardStore].
///
/// Fields extracted (case-insensitive element names):
///   * `NICKNAME`           → nick
///   * `N/GIVEN`            → first
///   * `N/FAMILY`           → last
///   * `EMAIL/USERID` (or `EMAIL` text) → email
class VCardDirectory implements UserSearchDirectory {
  VCardDirectory({
    required this.users,
    required this.vcards,
    required this.domain,
  });

  final UserStore users;
  final VCardStore vcards;
  final String domain;

  @override
  Iterable<UserSearchHit> all() sync* {
    for (final user in users.listUsers()) {
      final bare = '$user@$domain';
      final vc = vcards.get(bare);
      yield UserSearchHit(
        jid: bare,
        nick: _text(vc, ['NICKNAME']) ?? user,
        first: _text(vc, ['N', 'GIVEN']) ?? '',
        last: _text(vc, ['N', 'FAMILY']) ?? '',
        email: _text(vc, ['EMAIL', 'USERID']) ?? _text(vc, ['EMAIL']) ?? '',
      );
    }
  }

  static String? _text(Element? root, List<String> path) {
    if (root == null) return null;
    Element? cur = root;
    for (final seg in path) {
      cur = _firstChildCi(cur!, seg);
      if (cur == null) return null;
    }
    final t = _innerText(cur!).trim();
    return t.isEmpty ? null : t;
  }

  static Element? _firstChildCi(Element parent, String name) {
    final lo = name.toLowerCase();
    for (final c in parent.children.whereType<Element>()) {
      if (c.name.toLowerCase() == lo) return c;
    }
    return null;
  }

  static String _innerText(Element e) {
    final buf = StringBuffer();
    for (final c in e.children) {
      if (c is String) {
        buf.write(c);
      } else if (c is Element) {
        // For EMAIL where USERID may be absent and the address sits as
        // raw text alongside <INTERNET/> etc., concatenate.
        buf.write(_innerText(c));
      }
    }
    return buf.toString();
  }
}
