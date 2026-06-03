import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'namespaces.dart';

/// XEP-0317 Hat: a role/badge a participant wears in a MUC room.
class Hat {
  const Hat({required this.uri, this.title});
  final String uri;
  final String? title;
}

/// Minimal XEP-0045 (Multi-User Chat) service.
///
/// Supported:
///   * room auto-creation on first join (presence to `room@muc/nick`)
///   * occupant join broadcast with `<x xmlns='muc#user'><item/></x>`
///   * self-presence with status code 110
///   * groupchat message broadcast (`from=room/nick`)
///   * occupant leave (presence type=unavailable) with broadcast
///
/// NOT supported (yet): room configuration, history, kick/ban, moderators,
/// password rooms, anonymity modes, subject changes, disco#items room list.
class MucService {
  MucService({required this.host, Map<String, List<Hat>>? hats})
    : _hats = hats ?? const {};

  /// JID domain this service answers on (e.g. `conference.example.com`).
  final String host;

  /// XEP-0317 hats keyed by full occupant JID `room@host/nick`.
  final Map<String, List<Hat>> _hats;

  void _stampHats(Element p, String roomBare, String nick) {
    final hats = _hats['$roomBare/$nick'];
    if (hats == null || hats.isEmpty) return;
    final h = p.c('hats', {'xmlns': nsHats});
    for (final entry in hats) {
      final attrs = <String, String>{'uri': entry.uri};
      if (entry.title != null) attrs['title'] = entry.title!;
      h.c('hat', attrs);
    }
  }

  final Map<String, _Room> _rooms = {};

  /// Number of rooms currently tracked (test helper).
  int get roomCount => _rooms.length;

  /// Bare JIDs of all rooms (for disco#items on the MUC host).
  Iterable<String> get roomJids => _rooms.keys;

  /// Nicks of the occupants of [roomBareJid], in no particular order.
  Iterable<String> occupantsOf(String roomBareJid) {
    final r = _rooms[roomBareJid];
    if (r == null) return const [];
    return r.byNick.keys;
  }

  /// Handle a stanza addressed to this MUC domain. Returns true if the
  /// stanza was consumed.
  bool dispatch(Element stanza, JID from, void Function(JID, Element) deliver) {
    final to = stanza.attrs['to'];
    if (to == null || to.isEmpty) return false;
    final toJid = parseJid(to);
    if (toJid.domain != host) return false;

    if (stanza.name == 'presence') {
      _handlePresence(stanza, from, toJid, deliver);
      return true;
    }
    if (stanza.name == 'message') {
      _handleMessage(stanza, from, toJid, deliver);
      return true;
    }
    if (stanza.name == 'iq') {
      return _handleIq(stanza, from, toJid, deliver);
    }
    return false;
  }

  /// Synthesize unavailable presence on behalf of [fullJid] from every
  /// room it occupies. Called by the server when a session ends.
  void removeSession(JID fullJid, void Function(JID, Element) deliver) {
    final ownerKey = fullJid.toString();
    for (final room in _rooms.values.toList()) {
      final occupant = room.byFullJid[ownerKey];
      if (occupant == null) continue;
      _leave(room, occupant, status: null, deliver: deliver);
    }
  }

  void _handlePresence(
    Element pres,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final nick = toJid.resource;
    final type = pres.attrs['type'];
    var room = _rooms[roomBare];

    if (type == 'unavailable') {
      if (room == null) return;
      final occupant = room.byFullJid[from.toString()];
      if (occupant == null) return;
      _leave(room, occupant, status: pres.attrs['status'], deliver: deliver);
      return;
    }

    if (nick.isEmpty) {
      // Presence to bare room JID with no nick is an error.
      return;
    }

    // Nick collision: another occupant already uses this nick.
    if (room != null && room.byNick.containsKey(nick)) {
      final clash = room.byNick[nick]!;
      if (clash.fullJid.toString() != from.toString()) {
        final err = Element('presence', {
          'from': '$roomBare/$nick',
          'to': from.toString(),
          'type': 'error',
        });
        err.c('error', {'type': 'cancel', 'by': roomBare}).c('conflict', {
          'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas',
        });
        deliver(from, err);
        return;
      }
    }

    room ??= _rooms.putIfAbsent(roomBare, () => _Room(roomBare));
    final occupant = _Occupant(nick: nick, fullJid: from);
    room.byNick[nick] = occupant;
    room.byFullJid[from.toString()] = occupant;

    // Send each existing occupant's presence to the joiner.
    for (final o in room.byNick.values) {
      if (o.fullJid.toString() == from.toString()) continue;
      final p = Element('presence', {
        'from': '$roomBare/${o.nick}',
        'to': from.toString(),
      });
      p.c('x', {'xmlns': nsMucUser}).c('item', {
        'affiliation': 'none',
        'role': 'participant',
      });
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': o.occupantId});
      _stampHats(p, roomBare, o.nick);
      deliver(from, p);
    }

    // Broadcast the joiner's presence to all occupants (incl. self with 110).
    for (final o in room.byNick.values) {
      final p = Element('presence', {
        'from': '$roomBare/$nick',
        'to': o.fullJid.toString(),
      });
      final x = p.c('x', {'xmlns': nsMucUser});
      x.c('item', {'affiliation': 'none', 'role': 'participant'});
      if (o.fullJid.toString() == from.toString()) {
        x.c('status', {'code': '110'});
      }
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
      _stampHats(p, roomBare, occupant.nick);
      deliver(o.fullJid, p);
    }
  }

  /// XEP-0410 MUC Self-Ping: an occupant pings its own occupant JID
  /// (`room@host/nick`). Reply with iq-result if the sender is still a
  /// joined occupant with that nick; otherwise `<not-acceptable/>`.
  bool _handleIq(
    Element iq,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    if (iq.attrs['type'] != 'get') return false;
    final ping = iq.getChild('ping', nsPing);
    if (ping == null) return false;
    final id = iq.attrs['id'] ?? '';
    final roomBare = toJid.bare().toString();
    final nick = toJid.resource;
    final room = _rooms[roomBare];
    final occupant = room?.byFullJid[from.toString()];
    final stillJoined =
        occupant != null && nick.isNotEmpty && occupant.nick == nick;
    if (stillJoined) {
      final result = Element('iq', {
        'from': toJid.toString(),
        'to': from.toString(),
        'id': id,
        'type': 'result',
      });
      deliver(from, result);
    } else {
      final err = Element('iq', {
        'from': toJid.toString(),
        'to': from.toString(),
        'id': id,
        'type': 'error',
      });
      final e = err.c('error', {'type': 'cancel'});
      e.c('not-acceptable', {'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas'});
      deliver(from, err);
    }
    return true;
  }

  void _handleMessage(
    Element msg,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final type = msg.attrs['type'];
    if (type != 'groupchat') return; // private messages not implemented
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) return;
    final occupant = room.byFullJid[from.toString()];
    if (occupant == null) return;
    for (final o in room.byNick.values) {
      final m = Element('message', {
        'from': '$roomBare/${occupant.nick}',
        'to': o.fullJid.toString(),
        'type': 'groupchat',
      });
      final body = msg.getChildText('body');
      if (body != null) m.c('body').t(body);
      m.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
      deliver(o.fullJid, m);
    }
  }

  void _leave(
    _Room room,
    _Occupant occupant, {
    String? status,
    required void Function(JID, Element) deliver,
  }) {
    room.byNick.remove(occupant.nick);
    room.byFullJid.remove(occupant.fullJid.toString());
    final roomBare = room.bareJid;
    final unav = Element('presence', {
      'from': '$roomBare/${occupant.nick}',
      'to': occupant.fullJid.toString(),
      'type': 'unavailable',
    });
    final x = unav.c('x', {'xmlns': nsMucUser});
    x.c('item', {'affiliation': 'none', 'role': 'none'});
    x.c('status', {'code': '110'});
    if (status != null) unav.c('status').t(status);
    unav.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
    deliver(occupant.fullJid, unav);
    // Notify remaining occupants.
    for (final o in room.byNick.values) {
      final p = Element('presence', {
        'from': '$roomBare/${occupant.nick}',
        'to': o.fullJid.toString(),
        'type': 'unavailable',
      });
      p.c('x', {'xmlns': nsMucUser}).c('item', {
        'affiliation': 'none',
        'role': 'none',
      });
      if (status != null) p.c('status').t(status);
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
      deliver(o.fullJid, p);
    }
    if (room.byNick.isEmpty) {
      _rooms.remove(roomBare);
    }
  }
}

class _Room {
  _Room(this.bareJid);
  final String bareJid;
  final Map<String, _Occupant> byNick = {};
  final Map<String, _Occupant> byFullJid = {};
}

class _Occupant {
  _Occupant({required this.nick, required this.fullJid})
    : occupantId = _genOccupantId();
  final String nick;
  final JID fullJid;

  /// XEP-0421 anonymous unique id; stable for this membership only.
  final String occupantId;

  static int _seq = 0;
  static String _genOccupantId() {
    final n = ++_seq;
    final t = DateTime.now().microsecondsSinceEpoch;
    return 'oc-${t.toRadixString(16)}-${n.toRadixString(16)}';
  }
}
