import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'namespaces.dart';

/// XEP-0317 Hat: a role/badge a participant wears in a MUC room.
class Hat {
  const Hat({required this.uri, this.title});
  final String uri;
  final String? title;
}

/// XEP-0045 affiliation values.
abstract class MucAffiliation {
  static const owner = 'owner';
  static const admin = 'admin';
  static const member = 'member';
  static const none = 'none';
  static const outcast = 'outcast';
}

/// XEP-0045 role values.
abstract class MucRole {
  static const moderator = 'moderator';
  static const participant = 'participant';
  static const visitor = 'visitor';
  static const none = 'none';
}

/// Per-room configuration. Fields default to the open / public room
/// behaviour that the original minimal implementation provided.
class MucRoomConfig {
  MucRoomConfig({
    this.name = '',
    this.description = '',
    this.password,
    this.membersOnly = false,
    this.persistent = false,
    this.isPublic = true,
    this.changeSubjectByAll = true,
    this.maxHistoryMessages = 20,
    this.maxMamMessages = 1000,
    this.moderated = false,
  });

  String name;
  String description;
  String? password;
  bool membersOnly;
  bool persistent;
  bool isPublic;
  bool changeSubjectByAll;
  int maxHistoryMessages;

  /// XEP-0313 (MAM) per-room archive ring buffer size. Set to 0 to
  /// disable archiving for the room.
  int maxMamMessages;

  /// XEP-0045 §8.6: a moderated room admits non-admins as visitors
  /// (role=visitor) who require explicit voice grant to speak.
  bool moderated;
}

/// XEP-0045 (Multi-User Chat) service.
class MucService {
  MucService({
    required this.host,
    Map<String, List<Hat>>? hats,
  }) : _hats = hats ?? const {};

  /// JID domain this service answers on (e.g. `conference.example.com`).
  final String host;

  /// Static, ctor-seeded hats keyed by `<roomBare>/<nick>`. Kept for
  /// backwards-compat with the original Hat constructor API. Read-only.
  final Map<String, List<Hat>> _hats;

  /// XEP-0317 hats applied at runtime via the `<hats xmlns='urn:xmpp:hats:0'>`
  /// IQ. Keyed by `roomBare` then by the wearer's bare JID so hats
  /// survive nickname changes. Read by [_stampHats] in addition to the
  /// nick-keyed seed map.
  final Map<String, Map<String, List<Hat>>> _dynamicHats = {};

  final Map<String, _Room> _rooms = {};

  /// XEP-0421 §4: stable occupant-id registry per room. Survives room
  /// teardown (non-persistent rooms are destroyed when empty) so a user
  /// who re-creates / re-joins a room gets the same opaque identifier.
  final Map<String, Map<String, String>> _stableOccupantIds = {};

  /// Pre-register / configure a room before any joiner arrives, or
  /// update an existing room.
  void registerRoom(
    String bareJid, {
    MucRoomConfig? config,
    Map<String, String> affiliations = const {},
  }) {
    final cfg = config ?? MucRoomConfig();
    final r = _rooms.putIfAbsent(bareJid, () => _Room(bareJid, cfg));
    r.config = cfg;
    affiliations.forEach((j, a) => r.affiliations[j] = a);
  }

  int get roomCount => _rooms.length;
  Iterable<String> get roomJids => _rooms.keys;
  Iterable<String> get publicRoomJids =>
      _rooms.values.where((r) => r.config.isPublic).map((r) => r.bareJid);

  Iterable<String> occupantsOf(String roomBareJid) =>
      _rooms[roomBareJid]?.byNick.keys ?? const [];

  Map<String, String> affiliationsOf(String roomBareJid) {
    final r = _rooms[roomBareJid];
    if (r == null) return const {};
    return Map.unmodifiable(r.affiliations);
  }

  /// Current dynamic role of [nick] in [roomBareJid], or null if absent.
  String? roleOfNick(String roomBareJid, String nick) =>
      _rooms[roomBareJid]?.byNick[nick]?.role;

  String subjectOf(String roomBareJid) =>
      _rooms[roomBareJid]?.subject ?? '';

  /// Disco#info answer body for [roomBareJid] (or null if unknown).
  Element? roomDiscoInfo(String roomBareJid) {
    final r = _rooms[roomBareJid];
    if (r == null) return null;
    final q = Element('query', {'xmlns': nsDiscoInfo});
    q.c('identity', {
      'category': 'conference',
      'type': 'text',
      if (r.config.name.isNotEmpty) 'name': r.config.name,
    });
    q.c('feature', {'var': nsMuc});
    q.c('feature', {
      'var': r.config.isPublic ? 'muc_public' : 'muc_hidden',
    });
    q.c('feature', {
      'var': r.config.persistent ? 'muc_persistent' : 'muc_temporary',
    });
    q.c('feature', {
      'var': r.config.password == null
          ? 'muc_unsecured'
          : 'muc_passwordprotected',
    });
    q.c('feature', {
      'var': r.config.membersOnly ? 'muc_membersonly' : 'muc_open',
    });
    q.c('feature', {
      'var': r.config.moderated ? 'muc_moderated' : 'muc_unmoderated',
    });
    q.c('feature', {'var': nsOccupantId});
    if (r.config.maxMamMessages > 0) {
      q.c('feature', {'var': nsMam});
    }
    q.c('feature', {'var': nsRegister});

    final x = q.c('x', {'xmlns': nsXData, 'type': 'result'});
    _formField(x, 'FORM_TYPE', nsMucRoominfo, hidden: true);
    _formField(x, 'muc#roominfo_description', r.config.description);
    _formField(x, 'muc#roomconfig_roomname', r.config.name);
    _formField(x, 'muc#roominfo_occupants', '${r.byNick.length}');
    _formField(x, 'muc#roominfo_subject', r.subject);
    return q;
  }

  bool dispatch(
      Element stanza, JID from, void Function(JID, Element) deliver) {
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

  // ====================================================================
  // Presence
  // ====================================================================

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

    if (nick.isEmpty) return;

    final senderBare = from.bare().toString();
    final mucX = pres.getChild('x', nsMuc);

    if (room != null) {
      // Outcast.
      if (room.affiliations[senderBare] == MucAffiliation.outcast) {
        _sendPresenceError(roomBare, nick, from, 'forbidden', 'auth', deliver);
        return;
      }
      // Members-only.
      if (room.config.membersOnly) {
        final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
        const allowed = {
          MucAffiliation.owner,
          MucAffiliation.admin,
          MucAffiliation.member,
        };
        if (!allowed.contains(aff)) {
          _sendPresenceError(
            roomBare,
            nick,
            from,
            'registration-required',
            'auth',
            deliver,
          );
          return;
        }
      }
      // Password.
      if (room.config.password != null) {
        final supplied = mucX?.getChildText('password');
        if (supplied != room.config.password) {
          _sendPresenceError(
            roomBare,
            nick,
            from,
            'not-authorized',
            'auth',
            deliver,
          );
          return;
        }
      }
      // Nick collision.
      if (room.byNick.containsKey(nick)) {
        final clash = room.byNick[nick]!;
        if (clash.fullJid.toString() != from.toString()) {
          _sendPresenceError(
              roomBare, nick, from, 'conflict', 'cancel', deliver);
          return;
        }
      }
      // Reserved-nick collision: if [nick] is reserved by another bare
      // JID via XEP-0045 §7.10 in-room registration, reject.
      final reservedOwner = room.reservedNickOwner(nick);
      if (reservedOwner != null && reservedOwner != senderBare) {
        _sendPresenceError(
            roomBare, nick, from, 'conflict', 'cancel', deliver);
        return;
      }
    }

    final isNewRoom = room == null;
    room ??= _rooms.putIfAbsent(
      roomBare,
      () => _Room(roomBare, MucRoomConfig()),
    );
    if (isNewRoom) {
      room.affiliations[senderBare] = MucAffiliation.owner;
    }

    final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
    final role = _initialRoleFor(room, aff);
    // XEP-0421 §4: occupant-id MUST be stable across rejoins for the
    // same real user (bare JID) within a given room.
    final ids = _stableOccupantIds.putIfAbsent(roomBare, () => {});
    final stableId =
        ids.putIfAbsent(senderBare, _Occupant._genOccupantId);
    final occupant =
        _Occupant(nick: nick, fullJid: from, occupantId: stableId)
          ..role = role;
    room.byNick[nick] = occupant;
    room.byFullJid[from.toString()] = occupant;

    // Send each existing occupant's presence to the joiner.
    for (final o in room.byNick.values) {
      if (o.fullJid.toString() == from.toString()) continue;
      final oAff = room.affiliations[o.fullJid.bare().toString()] ??
          MucAffiliation.none;
      deliver(
        from,
        _buildOccupantPresence(
          roomBare: roomBare,
          occupant: o,
          to: from,
          affiliation: oAff,
          role: o.role,
          selfCode: false,
        ),
      );
    }

    // Broadcast joiner.
    for (final o in room.byNick.values) {
      deliver(
        o.fullJid,
        _buildOccupantPresence(
          roomBare: roomBare,
          occupant: occupant,
          to: o.fullJid,
          affiliation: aff,
          role: role,
          selfCode: o.fullJid.toString() == from.toString(),
          newRoomCode: isNewRoom && o.fullJid.toString() == from.toString(),
        ),
      );
    }

    // History, then subject.
    _deliverHistory(room, from, mucX, deliver);
    if (room.subject.isNotEmpty || room.subjectSetAt != null) {
      final m = Element('message', {
        'from': room.subjectFrom ?? roomBare,
        'to': from.toString(),
        'type': 'groupchat',
      });
      m.c('subject').t(room.subject);
      deliver(from, m);
    }
  }

  String _roleFor(String affiliation) {
    switch (affiliation) {
      case MucAffiliation.owner:
      case MucAffiliation.admin:
        return MucRole.moderator;
      case MucAffiliation.outcast:
        return MucRole.none;
      default:
        return MucRole.participant;
    }
  }

  /// Initial role at join time, factoring in XEP-0045 §8.6 moderated
  /// rooms: non-admins enter as visitors and require voice.
  String _initialRoleFor(_Room room, String affiliation) {
    final base = _roleFor(affiliation);
    if (room.config.moderated && base == MucRole.participant) {
      return MucRole.visitor;
    }
    return base;
  }

  Element _buildOccupantPresence({
    required String roomBare,
    required _Occupant occupant,
    required JID to,
    required String affiliation,
    required String role,
    required bool selfCode,
    bool newRoomCode = false,
  }) {
    final p = Element('presence', {
      'from': '$roomBare/${occupant.nick}',
      'to': to.toString(),
    });
    final x = p.c('x', {'xmlns': nsMucUser});
    x.c('item', {
      'affiliation': affiliation,
      'role': role,
    });
    if (selfCode) {
      x.c('status', {'code': '110'});
      if (newRoomCode) x.c('status', {'code': '201'});
    }
    p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
    _stampHats(p, roomBare, occupant);
    return p;
  }

  void _sendPresenceError(
    String roomBare,
    String nick,
    JID to,
    String condition,
    String etype,
    void Function(JID, Element) deliver,
  ) {
    final err = Element('presence', {
      'from': '$roomBare/$nick',
      'to': to.toString(),
      'type': 'error',
    });
    err
        .c('error', {'type': etype, 'by': roomBare})
        .c(condition, {'xmlns': nsStanzas});
    deliver(to, err);
  }

  // ====================================================================
  // History
  // ====================================================================

  void _deliverHistory(
    _Room room,
    JID to,
    Element? mucX,
    void Function(JID, Element) deliver,
  ) {
    if (room.config.maxHistoryMessages <= 0) return;
    if (room.history.isEmpty) return;
    var max = room.config.maxHistoryMessages;
    final history = mucX?.getChild('history');
    if (history != null) {
      final stanzasAttr = history.attrs['maxstanzas'];
      if (stanzasAttr != null) {
        max = int.tryParse(stanzasAttr) ?? max;
      }
      if (max == 0) return;
    }
    final slice = room.history.length <= max
        ? room.history
        : room.history.sublist(room.history.length - max);
    for (final h in slice) {
      final m = Element('message', {
        'from': '${room.bareJid}/${h.nick}',
        'to': to.toString(),
        'type': 'groupchat',
      });
      if (h.body != null) m.c('body').t(h.body!);
      m.c('delay', {
        'xmlns': nsOfflineDelay,
        'from': room.bareJid,
        'stamp': h.at.toUtc().toIso8601String(),
      });
      m.c('occupant-id', {'xmlns': nsOccupantId, 'id': h.occupantId});
      deliver(to, m);
    }
  }

  // ====================================================================
  // IQ
  // ====================================================================

  bool _handleIq(
    Element iq,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final type = iq.attrs['type'];
    final id = iq.attrs['id'] ?? '';

    if (type == 'get' && iq.getChild('ping', nsPing) != null) {
      return _handleSelfPing(iq, from, toJid, deliver);
    }

    final ownerQ = iq.getChild('query', nsMucOwner);
    if (ownerQ != null) {
      return _handleOwnerIq(iq, from, toJid, type, id, ownerQ, deliver);
    }

    final adminQ = iq.getChild('query', nsMucAdmin);
    if (adminQ != null) {
      return _handleAdminIq(iq, from, toJid, type, id, adminQ, deliver);
    }

    final mamQ = iq.getChild('query', nsMam);
    if (mamQ != null) {
      return _handleMamIq(iq, from, toJid, type, id, mamQ, deliver);
    }

    final regQ = iq.getChild('query', nsRegister);
    if (regQ != null) {
      return _handleRegisterIq(iq, from, toJid, type, id, regQ, deliver);
    }

    final hatsQ = iq.getChild('hats', nsHats);
    if (hatsQ != null) {
      return _handleHatsIq(iq, from, toJid, type, id, hatsQ, deliver);
    }

    final pubsubQ = iq.getChild('pubsub', nsPubsub);
    if (pubsubQ != null) {
      return _handleAvatarPubsubIq(iq, from, toJid, type, id, pubsubQ, deliver);
    }
    return false;
  }

  bool _handleSelfPing(
    Element iq,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final id = iq.attrs['id'] ?? '';
    final roomBare = toJid.bare().toString();
    final nick = toJid.resource;
    final room = _rooms[roomBare];
    final occupant = room?.byFullJid[from.toString()];
    final stillJoined =
        occupant != null && nick.isNotEmpty && occupant.nick == nick;
    if (stillJoined) {
      deliver(
        from,
        Element('iq', {
          'from': toJid.toString(),
          'to': from.toString(),
          'id': id,
          'type': 'result',
        }),
      );
    } else {
      _sendIqError(toJid, from, id, 'not-acceptable', 'cancel', deliver);
    }
    return true;
  }

  bool _handleOwnerIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element ownerQ,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final senderBare = from.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }
    final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
    if (aff != MucAffiliation.owner) {
      _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
      return true;
    }

    if (type == 'get') {
      _replyOwnerConfigForm(toJid, from, id, room, deliver);
      return true;
    }
    if (type != 'set') {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }

    final destroy = ownerQ.getChild('destroy');
    if (destroy != null) {
      _destroyRoom(room, destroy, deliver);
      _sendIqResult(toJid, from, id, deliver);
      return true;
    }

    final x = ownerQ.getChild('x', nsXData);
    if (x != null) {
      _applyConfigForm(room, x);
      _sendIqResult(toJid, from, id, deliver);
      return true;
    }

    _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
    return true;
  }

  void _replyOwnerConfigForm(
    JID toJid,
    JID from,
    String id,
    _Room room,
    void Function(JID, Element) deliver,
  ) {
    final iq = Element('iq', {
      'from': toJid.bare().toString(),
      'to': from.toString(),
      'id': id,
      'type': 'result',
    });
    final q = iq.c('query', {'xmlns': nsMucOwner});
    final x = q.c('x', {'xmlns': nsXData, 'type': 'form'});
    _formField(x, 'FORM_TYPE', nsMucRoomconfig, hidden: true);
    _formField(x, 'muc#roomconfig_roomname', room.config.name,
        ftype: 'text-single');
    _formField(x, 'muc#roomconfig_roomdesc', room.config.description,
        ftype: 'text-single');
    _formField(
      x,
      'muc#roomconfig_passwordprotectedroom',
      room.config.password != null ? '1' : '0',
      ftype: 'boolean',
    );
    _formField(
      x,
      'muc#roomconfig_roomsecret',
      room.config.password ?? '',
      ftype: 'text-private',
    );
    _formField(
      x,
      'muc#roomconfig_membersonly',
      room.config.membersOnly ? '1' : '0',
      ftype: 'boolean',
    );
    _formField(
      x,
      'muc#roomconfig_persistentroom',
      room.config.persistent ? '1' : '0',
      ftype: 'boolean',
    );
    _formField(
      x,
      'muc#roomconfig_publicroom',
      room.config.isPublic ? '1' : '0',
      ftype: 'boolean',
    );
    _formField(
      x,
      'muc#roomconfig_changesubject',
      room.config.changeSubjectByAll ? '1' : '0',
      ftype: 'boolean',
    );
    _formField(
      x,
      'muc#roomconfig_historylength',
      '${room.config.maxHistoryMessages}',
      ftype: 'text-single',
    );
    deliver(from, iq);
  }

  void _applyConfigForm(_Room room, Element x) {
    String? readField(String name) {
      for (final f in x.getChildren('field')) {
        if (f.attrs['var'] == name) return f.getChildText('value');
      }
      return null;
    }

    bool readBool(String name, bool current) {
      final v = readField(name);
      if (v == null) return current;
      return v == '1' || v == 'true';
    }

    int readInt(String name, int current) {
      final v = readField(name);
      if (v == null) return current;
      return int.tryParse(v) ?? current;
    }

    room.config.name = readField('muc#roomconfig_roomname') ?? room.config.name;
    room.config.description =
        readField('muc#roomconfig_roomdesc') ?? room.config.description;
    final pwProt = readBool(
      'muc#roomconfig_passwordprotectedroom',
      room.config.password != null,
    );
    final pw = readField('muc#roomconfig_roomsecret');
    if (pwProt && pw != null && pw.isNotEmpty) {
      room.config.password = pw;
    } else if (!pwProt) {
      room.config.password = null;
    }
    room.config.membersOnly =
        readBool('muc#roomconfig_membersonly', room.config.membersOnly);
    room.config.persistent =
        readBool('muc#roomconfig_persistentroom', room.config.persistent);
    room.config.isPublic =
        readBool('muc#roomconfig_publicroom', room.config.isPublic);
    room.config.changeSubjectByAll = readBool(
      'muc#roomconfig_changesubject',
      room.config.changeSubjectByAll,
    );
    room.config.maxHistoryMessages = readInt(
      'muc#roomconfig_historylength',
      room.config.maxHistoryMessages,
    );
  }

  void _destroyRoom(
    _Room room,
    Element destroy,
    void Function(JID, Element) deliver,
  ) {
    final reason = destroy.getChildText('reason');
    final altJid = destroy.attrs['jid'];
    for (final o in room.byNick.values.toList()) {
      final p = Element('presence', {
        'from': '${room.bareJid}/${o.nick}',
        'to': o.fullJid.toString(),
        'type': 'unavailable',
      });
      final x = p.c('x', {'xmlns': nsMucUser});
      x.c('item', {
        'affiliation': MucAffiliation.none,
        'role': MucRole.none,
      });
      final d = x.c('destroy');
      if (altJid != null && altJid.isNotEmpty) d.attrs['jid'] = altJid;
      if (reason != null && reason.isNotEmpty) d.c('reason').t(reason);
      deliver(o.fullJid, p);
    }
    _rooms.remove(room.bareJid);
  }

  bool _handleAdminIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element adminQ,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }
    final senderBare = from.bare().toString();
    final senderAff = room.affiliations[senderBare] ?? MucAffiliation.none;
    final isOwner = senderAff == MucAffiliation.owner;
    final isAdmin = isOwner || senderAff == MucAffiliation.admin;

    if (type == 'get') {
      final filter = adminQ.getChild('item');
      if (filter == null) {
        _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
        return true;
      }
      if (!isAdmin) {
        _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
        return true;
      }
      _replyAdminList(toJid, from, id, room, filter, deliver);
      return true;
    }
    if (type != 'set') {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }
    if (!isAdmin) {
      _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
      return true;
    }

    for (final item in adminQ.getChildren('item')) {
      final newAff = item.attrs['affiliation'];
      final newRole = item.attrs['role'];
      final targetJid = item.attrs['jid'];
      final targetNick = item.attrs['nick'];
      final reason = item.getChildText('reason');

      if (newAff != null) {
        if ((newAff == MucAffiliation.owner ||
                newAff == MucAffiliation.admin) &&
            !isOwner) {
          _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
          return true;
        }
        if (targetJid == null || targetJid.isEmpty) {
          _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
          return true;
        }
        _changeAffiliation(room, targetJid, newAff, reason, deliver);
      } else if (newRole != null) {
        // Role changes (grant/revoke voice, moderator, kick) require
        // the sender to be a moderator IN the room right now.
        final senderOcc = _findOccupantByBareJid(room, senderBare);
        final isMod = senderOcc?.role == MucRole.moderator;
        if (!isMod) {
          _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
          return true;
        }
        // Only owners may grant/revoke moderator role.
        if (newRole == MucRole.moderator && !isOwner) {
          _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
          return true;
        }
        if (targetNick == null || targetNick.isEmpty) {
          _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
          return true;
        }
        _changeRole(room, targetNick, newRole, reason, deliver);
      }
    }
    _sendIqResult(toJid, from, id, deliver);
    return true;
  }

  void _replyAdminList(
    JID toJid,
    JID from,
    String id,
    _Room room,
    Element filter,
    void Function(JID, Element) deliver,
  ) {
    final aff = filter.attrs['affiliation'];
    final reqRole = filter.attrs['role'];
    final iq = Element('iq', {
      'from': toJid.bare().toString(),
      'to': from.toString(),
      'id': id,
      'type': 'result',
    });
    final q = iq.c('query', {'xmlns': nsMucAdmin});
    if (aff != null) {
      room.affiliations.forEach((j, a) {
        if (a == aff) q.c('item', {'affiliation': a, 'jid': j});
      });
    } else if (reqRole != null) {
      for (final o in room.byNick.values) {
        if (o.role == reqRole) {
          q.c('item', {
            'role': o.role,
            'nick': o.nick,
            'jid': o.fullJid.toString(),
          });
        }
      }
    }
    deliver(from, iq);
  }

  void _changeAffiliation(
    _Room room,
    String targetBare,
    String newAff,
    String? reason,
    void Function(JID, Element) deliver,
  ) {
    if (newAff == MucAffiliation.none) {
      room.affiliations.remove(targetBare);
    } else {
      room.affiliations[targetBare] = newAff;
    }
    if (newAff == MucAffiliation.outcast) {
      for (final o in room.byNick.values.toList()) {
        if (o.fullJid.bare().toString() == targetBare) {
          _ejectOccupant(room, o, reason, code: '301', deliver: deliver);
        }
      }
    } else {
      for (final o in room.byNick.values) {
        if (o.fullJid.bare().toString() == targetBare) {
          final newRole = _roleFor(newAff);
          o.role = newRole;
          _broadcastItemUpdate(room, o, newAff, newRole, deliver);
        }
      }
    }
  }

  void _changeRole(
    _Room room,
    String targetNick,
    String newRole,
    String? reason,
    void Function(JID, Element) deliver,
  ) {
    final occ = room.byNick[targetNick];
    if (occ == null) return;
    if (newRole == MucRole.none) {
      _ejectOccupant(room, occ, reason, code: '307', deliver: deliver);
      return;
    }
    final aff = room.affiliations[occ.fullJid.bare().toString()] ??
        MucAffiliation.none;
    occ.role = newRole;
    _broadcastItemUpdate(room, occ, aff, newRole, deliver);
  }

  _Occupant? _findOccupantByBareJid(_Room room, String bareJid) {
    for (final o in room.byNick.values) {
      if (o.fullJid.bare().toString() == bareJid) return o;
    }
    return null;
  }

  void _broadcastItemUpdate(
    _Room room,
    _Occupant occ,
    String affiliation,
    String role,
    void Function(JID, Element) deliver,
  ) {
    for (final o in room.byNick.values) {
      final p = Element('presence', {
        'from': '${room.bareJid}/${occ.nick}',
        'to': o.fullJid.toString(),
      });
      final x = p.c('x', {'xmlns': nsMucUser});
      x.c('item', {'affiliation': affiliation, 'role': role});
      if (o.fullJid.toString() == occ.fullJid.toString()) {
        x.c('status', {'code': '110'});
      }
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occ.occupantId});
      deliver(o.fullJid, p);
    }
  }

  void _ejectOccupant(
    _Room room,
    _Occupant occ,
    String? reason, {
    required String code,
    required void Function(JID, Element) deliver,
  }) {
    room.byNick.remove(occ.nick);
    room.byFullJid.remove(occ.fullJid.toString());

    final p1 = Element('presence', {
      'from': '${room.bareJid}/${occ.nick}',
      'to': occ.fullJid.toString(),
      'type': 'unavailable',
    });
    final x1 = p1.c('x', {'xmlns': nsMucUser});
    x1.c('item', {
      'affiliation': MucAffiliation.none,
      'role': MucRole.none,
    });
    x1.c('status', {'code': '110'});
    x1.c('status', {'code': code});
    if (reason != null && reason.isNotEmpty) p1.c('status').t(reason);
    p1.c('occupant-id', {'xmlns': nsOccupantId, 'id': occ.occupantId});
    deliver(occ.fullJid, p1);

    for (final o in room.byNick.values) {
      final p = Element('presence', {
        'from': '${room.bareJid}/${occ.nick}',
        'to': o.fullJid.toString(),
        'type': 'unavailable',
      });
      final x = p.c('x', {'xmlns': nsMucUser});
      x.c('item', {
        'affiliation': MucAffiliation.none,
        'role': MucRole.none,
      });
      x.c('status', {'code': code});
      if (reason != null && reason.isNotEmpty) p.c('status').t(reason);
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occ.occupantId});
      deliver(o.fullJid, p);
    }

    if (room.byNick.isEmpty && !room.config.persistent) {
      _rooms.remove(room.bareJid);
    }
  }

  // ====================================================================
  // MAM (XEP-0313 v2 for MUC)
  // ====================================================================

  bool _handleMamIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element query,
    void Function(JID, Element) deliver,
  ) {
    if (type != 'set') {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }
    if (room.config.maxMamMessages <= 0) {
      _sendIqError(
          toJid, from, id, 'feature-not-implemented', 'cancel', deliver);
      return true;
    }
    // Only current occupants may query the room archive.
    if (room.byFullJid[from.toString()] == null) {
      _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
      return true;
    }

    final queryId = query.attrs['queryid'];
    String? withBare;
    DateTime? startTime;
    DateTime? endTime;
    final x = query.getChild('x', nsXData) ?? query.getChild('x');
    if (x != null) {
      String? formType;
      for (final f in x.getChildren('field')) {
        final v = f.attrs['var'];
        final val = f.getChildText('value');
        switch (v) {
          case 'FORM_TYPE':
            formType = val;
          case 'with':
            if (val != null && val.isNotEmpty) {
              withBare = parseJid(val).bare().toString();
            }
          case 'start':
            if (val != null && val.isNotEmpty) {
              startTime = DateTime.tryParse(val)?.toUtc();
              if (startTime == null) {
                _sendIqError(
                    toJid, from, id, 'bad-request', 'modify', deliver);
                return true;
              }
            }
          case 'end':
            if (val != null && val.isNotEmpty) {
              endTime = DateTime.tryParse(val)?.toUtc();
              if (endTime == null) {
                _sendIqError(
                    toJid, from, id, 'bad-request', 'modify', deliver);
                return true;
              }
            }
        }
      }
      if (formType != null && formType != nsMam) {
        _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
        return true;
      }
    }

    var all = room.mamArchive.toList(growable: false);
    if (withBare != null) {
      final w = withBare;
      all = all.where((e) => e.senderBare == w).toList(growable: false);
    }
    if (startTime != null) {
      final s = startTime;
      all = all.where((e) => !e.at.isBefore(s)).toList(growable: false);
    }
    if (endTime != null) {
      final e0 = endTime;
      all = all.where((e) => !e.at.isAfter(e0)).toList(growable: false);
    }
    final total = all.length;

    final rsm = query.getChild('set', nsRsm);
    int? max;
    String? after;
    Element? beforeEl;
    int? indexStart;
    if (rsm != null) {
      final m = rsm.getChildText('max');
      if (m != null) max = int.tryParse(m);
      after = rsm.getChildText('after');
      beforeEl = rsm.getChild('before');
      final idx = rsm.getChildText('index');
      if (idx != null) indexStart = int.tryParse(idx);
    }
    int start;
    if (after != null && after.isNotEmpty) {
      final idx = all.indexWhere((e) => e.id == after);
      start = idx < 0 ? total : idx + 1;
    } else if (beforeEl != null) {
      final bid = beforeEl.text;
      if (bid.isEmpty) {
        start = max == null ? 0 : (total - max).clamp(0, total);
      } else {
        final idx = all.indexWhere((e) => e.id == bid);
        final end = idx < 0 ? total : idx;
        start = max == null ? 0 : (end - max).clamp(0, end);
      }
    } else if (indexStart != null) {
      start = indexStart.clamp(0, total);
    } else {
      start = 0;
    }
    final end = max == null ? total : (start + max).clamp(0, total);
    final page = all.sublist(start, end);

    for (final entry in page) {
      final m = Element('message', {
        'from': roomBare,
        'to': from.toString(),
      });
      final result = m.c('result', {'xmlns': nsMam, 'id': entry.id});
      if (queryId != null) result.attrs['queryid'] = queryId;
      final fwd = result.c('forwarded', {'xmlns': nsForward});
      fwd.c('delay', {
        'xmlns': nsOfflineDelay,
        'stamp': entry.at.toIso8601String(),
      });
      final inner = _deepClone(entry.stanza);
      inner.attrs['xmlns'] = 'jabber:client';
      fwd.appendChild(inner);
      deliver(from, m);
    }
    final fin = Element('iq', {
      'from': roomBare,
      'to': from.toString(),
      'id': id,
      'type': 'result',
    });
    final complete = end >= total;
    final fEl = fin.c('fin', {
      'xmlns': nsMam,
      'complete': complete ? 'true' : 'false',
    });
    if (queryId != null) fEl.attrs['queryid'] = queryId;
    final setEl = fEl.c('set', {'xmlns': nsRsm});
    if (page.isNotEmpty) {
      setEl.c('first', {'index': '$start'}).t(page.first.id);
      setEl.c('last').t(page.last.id);
    }
    setEl.c('count').t('$total');
    deliver(from, fin);
    return true;
  }

  static Element _deepClone(Element src) {
    final el = Element(src.name, Map.of(src.attrs));
    for (final c in src.children) {
      if (c is Element) {
        el.appendChild(_deepClone(c));
      } else if (c is String) {
        el.t(c);
      }
    }
    return el;
  }

  // ====================================================================
  // XEP-0045 §7.10 / XEP-0077 in-room registration
  // ====================================================================

  bool _handleRegisterIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element query,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final senderBare = from.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }
    final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
    if (aff == MucAffiliation.outcast) {
      _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
      return true;
    }

    if (type == 'get') {
      _replyRegisterForm(toJid, from, id, room, senderBare, deliver);
      return true;
    }
    if (type != 'set') {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }

    // Unregister: <remove/>.
    if (query.getChild('remove') != null) {
      room.reservedNicks.remove(senderBare);
      // Drop member affiliation (but keep owner/admin if higher).
      if (room.affiliations[senderBare] == MucAffiliation.member) {
        room.affiliations.remove(senderBare);
      }
      _sendIqResult(toJid, from, id, deliver);
      return true;
    }

    // Extract desired nick: prefer data-form muc#register_roomnick,
    // fall back to legacy <username>.
    String? nick;
    final x = query.getChild('x', nsXData);
    if (x != null) {
      for (final f in x.getChildren('field')) {
        if (f.attrs['var'] == 'muc#register_roomnick') {
          nick = f.getChildText('value');
        }
      }
    }
    nick ??= query.getChildText('username');
    if (nick == null || nick.isEmpty) {
      _sendIqError(toJid, from, id, 'not-acceptable', 'modify', deliver);
      return true;
    }
    final reservedBy = room.reservedNickOwner(nick);
    if (reservedBy != null && reservedBy != senderBare) {
      _sendIqError(toJid, from, id, 'conflict', 'cancel', deliver);
      return true;
    }
    room.reservedNicks[senderBare] = nick;
    if (room.affiliations[senderBare] == null ||
        room.affiliations[senderBare] == MucAffiliation.none) {
      room.affiliations[senderBare] = MucAffiliation.member;
    }
    _sendIqResult(toJid, from, id, deliver);
    return true;
  }

  void _replyRegisterForm(
    JID toJid,
    JID from,
    String id,
    _Room room,
    String senderBare,
    void Function(JID, Element) deliver,
  ) {
    final iq = Element('iq', {
      'from': toJid.bare().toString(),
      'to': from.toString(),
      'id': id,
      'type': 'result',
    });
    final q = iq.c('query', {'xmlns': nsRegister});
    final already = room.reservedNicks[senderBare];
    if (already != null) {
      q.c('registered');
      q.c('username').t(already);
    }
    q.c('instructions').t('Reserve a nickname in this room.');
    final x = q.c('x', {'xmlns': nsXData, 'type': 'form'});
    _formField(x, 'FORM_TYPE', nsMucRegister, hidden: true);
    _formField(x, 'muc#register_roomnick', already ?? '',
        ftype: 'text-single');
    deliver(from, iq);
  }

  // ====================================================================
  // XEP-0317 Hats
  // ====================================================================

  /// XEP-0317 §3: owners assign or remove `<hat/>`s on room occupants
  /// via a `<hats xmlns='urn:xmpp:hats:0'>` set-iq carrying
  /// `<addhats>` / `<removehats>` blocks. Each block lists one or more
  /// `<user jid='...'><hat uri='...' [title='...']/></user>` entries.
  /// After applying the changes the affected occupants' presence is
  /// re-broadcast so other participants see the updated hat list.
  bool _handleHatsIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element hatsQ,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }
    if (type != 'set') {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }
    final senderBare = from.bare().toString();
    final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
    if (aff != MucAffiliation.owner && aff != MucAffiliation.admin) {
      _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
      return true;
    }

    final addBlock = hatsQ.getChild('addhats');
    final removeBlock = hatsQ.getChild('removehats');
    if (addBlock == null && removeBlock == null) {
      _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
      return true;
    }

    final touchedJids = <String>{};
    final perRoom = _dynamicHats.putIfAbsent(roomBare, () => {});

    if (addBlock != null) {
      for (final user in addBlock.getChildren('user').whereType<Element>()) {
        final jid = user.attrs['jid'];
        if (jid == null || jid.isEmpty) continue;
        final list = perRoom.putIfAbsent(jid, () => <Hat>[]);
        for (final h in user.getChildren('hat').whereType<Element>()) {
          final uri = h.attrs['uri'];
          if (uri == null || uri.isEmpty) continue;
          list.removeWhere((existing) => existing.uri == uri);
          list.add(Hat(uri: uri, title: h.attrs['title']));
        }
        touchedJids.add(jid);
      }
    }
    if (removeBlock != null) {
      for (final user in removeBlock.getChildren('user').whereType<Element>()) {
        final jid = user.attrs['jid'];
        if (jid == null || jid.isEmpty) continue;
        final list = perRoom[jid];
        if (list == null) continue;
        final hatChildren =
            user.getChildren('hat').whereType<Element>().toList();
        if (hatChildren.isEmpty) {
          // Empty <user/> wipes every hat for that user.
          perRoom.remove(jid);
        } else {
          for (final h in hatChildren) {
            final uri = h.attrs['uri'];
            if (uri == null) continue;
            list.removeWhere((existing) => existing.uri == uri);
          }
          if (list.isEmpty) perRoom.remove(jid);
        }
        touchedJids.add(jid);
      }
    }

    _sendIqResult(toJid, from, id, deliver);

    // Re-broadcast presence for each touched user that has a live
    // occupant in the room so other participants see the new hats.
    for (final wearerBare in touchedJids) {
      _Occupant? wearer;
      for (final occ in room.byNick.values) {
        if (occ.fullJid.bare().toString() == wearerBare) {
          wearer = occ;
          break;
        }
      }
      if (wearer == null) continue;
      final wearerAff =
          room.affiliations[wearerBare] ?? MucAffiliation.none;
      for (final viewer in room.byNick.values) {
        deliver(
          viewer.fullJid,
          _buildOccupantPresence(
            roomBare: roomBare,
            occupant: wearer,
            to: viewer.fullJid,
            affiliation: wearerAff,
            role: wearer.role,
            selfCode:
                viewer.fullJid.toString() == wearer.fullJid.toString(),
          ),
        );
      }
    }
    return true;
  }

  // ====================================================================
  // XEP-0486 MUC Avatars
  // ====================================================================

  /// Pubsub-shaped IQ to a room JID. Only the avatar:data and
  /// avatar:metadata nodes are accepted (XEP-0486 §3). Publish is
  /// owner-only; get is open to anyone who can address the room.
  bool _handleAvatarPubsubIq(
    Element iq,
    JID from,
    JID toJid,
    String? type,
    String id,
    Element pubsubQ,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
      return true;
    }

    final publish = pubsubQ.getChild('publish');
    final items = pubsubQ.getChild('items');

    if (type == 'set' && publish != null) {
      final node = publish.attrs['node'];
      if (node != nsAvatarData && node != nsAvatarMetadata) {
        _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
        return true;
      }
      final senderBare = from.bare().toString();
      final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
      if (aff != MucAffiliation.owner) {
        _sendIqError(toJid, from, id, 'forbidden', 'auth', deliver);
        return true;
      }
      final item = publish.getChild('item');
      if (item == null) {
        _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
        return true;
      }
      final payload = item.childElements.isEmpty
          ? null
          : item.childElements.first;
      final itemId = item.attrs['id'] ?? 'current';
      if (node == nsAvatarData) {
        if (payload == null ||
            payload.name != 'data' ||
            payload.attrs['xmlns'] != nsAvatarData) {
          _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
          return true;
        }
        room.avatarData = _deepClone(payload);
        room.avatarDataItemId = itemId;
      } else {
        if (payload == null ||
            payload.name != 'metadata' ||
            payload.attrs['xmlns'] != nsAvatarMetadata) {
          _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
          return true;
        }
        room.avatarMetadata = _deepClone(payload);
        room.avatarMetadataItemId = itemId;
      }
      _sendIqResult(toJid, from, id, deliver);
      return true;
    }

    if (type == 'get' && items != null) {
      final node = items.attrs['node'];
      Element? payload;
      String? itemId;
      if (node == nsAvatarData) {
        payload = room.avatarData;
        itemId = room.avatarDataItemId;
      } else if (node == nsAvatarMetadata) {
        payload = room.avatarMetadata;
        itemId = room.avatarMetadataItemId;
      } else {
        _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
        return true;
      }
      if (payload == null) {
        _sendIqError(toJid, from, id, 'item-not-found', 'cancel', deliver);
        return true;
      }
      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': toJid.toString(),
        'to': from.toString(),
      });
      final ps = reply.c('pubsub', {'xmlns': nsPubsub});
      final itemsEl = ps.c('items', {'node': node!});
      itemsEl
          .c('item', {'id': itemId!})
          .appendChild(_deepClone(payload));
      deliver(from, reply);
      return true;
    }

    _sendIqError(toJid, from, id, 'bad-request', 'modify', deliver);
    return true;
  }

  // ====================================================================
  // Message
  // ====================================================================
  // XEP-0045 §7.5 private messages
  // ====================================================================

  void _handlePrivateMessage(
    Element msg,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final targetNick = toJid.resource;
    final room = _rooms[roomBare];
    if (room == null) {
      _bounceMessageError(msg, from, 'item-not-found', 'cancel', deliver);
      return;
    }
    final senderOcc = room.byFullJid[from.toString()];
    if (senderOcc == null) {
      _bounceMessageError(msg, from, 'not-acceptable', 'modify', deliver);
      return;
    }
    final targetOcc = room.byNick[targetNick];
    if (targetOcc == null) {
      _bounceMessageError(msg, from, 'item-not-found', 'cancel', deliver);
      return;
    }
    // Clone the original (preserving body, chat states, etc.), then
    // rewrite the address triple and tag with an empty muc#user marker
    // so the recipient can distinguish a MUC PM from a bare 1:1 chat.
    final out = _deepClone(msg);
    out.attrs['from'] = '$roomBare/${senderOcc.nick}';
    out.attrs['to'] = targetOcc.fullJid.toString();
    if (out.attrs['type'] == null) {
      out.attrs['type'] = 'chat';
    }
    if (out.getChild('x', nsMucUser) == null) {
      out.c('x', {'xmlns': nsMucUser});
    }
    // Stamp occupant-id of the sender (XEP-0421) for tamper-resistant ID.
    if (out.getChild('occupant-id', nsOccupantId) == null) {
      out.c('occupant-id',
          {'xmlns': nsOccupantId, 'id': senderOcc.occupantId});
    }
    deliver(targetOcc.fullJid, out);
  }

  void _handleMessage(
    Element msg,
    JID from,
    JID toJid,
    void Function(JID, Element) deliver,
  ) {
    final type = msg.attrs['type'];

    // XEP-0045 §7.5: private messages addressed to room@conf/nick.
    if (toJid.resource.isNotEmpty && type != 'groupchat') {
      _handlePrivateMessage(msg, from, toJid, deliver);
      return;
    }

    // XEP-0045 §7.8: mediated invitations / declines.
    final mucUserX = msg.getChild('x', nsMucUser);
    if (mucUserX != null && type != 'groupchat' && type != 'error') {
      final invite = mucUserX.getChild('invite');
      final decline = mucUserX.getChild('decline');
      if (invite != null) {
        _handleInvite(msg, from, toJid, mucUserX, invite, deliver);
        return;
      }
      if (decline != null) {
        _handleDecline(msg, from, toJid, decline, deliver);
        return;
      }
    }

    if (type != 'groupchat') return;
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) return;
    final occupant = room.byFullJid[from.toString()];
    if (occupant == null) return;

    final subjectChild = msg.getChild('subject');
    final body = msg.getChildText('body');
    final senderBare = from.bare().toString();
    final aff = room.affiliations[senderBare] ?? MucAffiliation.none;
    final isMod = aff == MucAffiliation.owner || aff == MucAffiliation.admin;

    if (subjectChild != null && body == null) {
      if (!room.config.changeSubjectByAll && !isMod) {
        final err = Element('message', {
          'from': roomBare,
          'to': from.toString(),
          'type': 'error',
        });
        err.c('error', {'type': 'auth'}).c('forbidden', {'xmlns': nsStanzas});
        deliver(from, err);
        return;
      }
      final newSubject =
          subjectChild.children.whereType<String>().join();
      room.subject = newSubject;
      room.subjectFrom = '$roomBare/${occupant.nick}';
      room.subjectSetAt = DateTime.now().toUtc();
      for (final o in room.byNick.values) {
        final m = Element('message', {
          'from': '$roomBare/${occupant.nick}',
          'to': o.fullJid.toString(),
          'type': 'groupchat',
        });
        m.c('subject').t(newSubject);
        deliver(o.fullJid, m);
      }
      return;
    }

    // XEP-0085 chat-state notifications, XEP-0359 origin-id/stanza-id,
    // XEP-0428 fallback, XEP-0461 reply, XEP-0424 retract, XEP-0444
    // reactions and any other client-attached payloads are preserved
    // verbatim by [_cloneMessageForReflection]; only a client-supplied
    // <occupant-id/> (XEP-0421 §4) is stripped and replaced with our
    // server-stamped value to prevent occupant-id spoofing.
    for (final o in room.byNick.values) {
      final m = _cloneMessageForReflection(
        msg,
        from: '$roomBare/${occupant.nick}',
        to: o.fullJid.toString(),
        occupantId: occupant.occupantId,
      );
      deliver(o.fullJid, m);
    }
    if (room.config.maxHistoryMessages > 0) {
      room.pushHistory(
        nick: occupant.nick,
        body: body,
        occupantId: occupant.occupantId,
      );
    }
    if (room.config.maxMamMessages > 0 &&
        (body != null || msg.getChild('apply-to', nsFasten) != null)) {
      // Archive the canonical broadcast form (from = room/nick), so a
      // later MAM query sees what an occupant would have seen.
      final archived = _cloneMessageForReflection(
        msg,
        from: '$roomBare/${occupant.nick}',
        to: null,
        occupantId: occupant.occupantId,
      );
      room.pushMam(
        senderBare: senderBare,
        stanza: archived,
      );
    }
  }

  // ====================================================================
  // XEP-0045 §7.8 mediated invitations / declines
  // ====================================================================

  void _handleInvite(
    Element msg,
    JID from,
    JID toJid,
    Element mucUserX,
    Element invite,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final inviterBare = from.bare().toString();
    final inviteeStr = invite.attrs['to'];
    if (inviteeStr == null || inviteeStr.isEmpty) {
      _bounceMessageError(msg, from, 'bad-request', 'modify', deliver);
      return;
    }
    final room = _rooms[roomBare];
    if (room == null) {
      _bounceMessageError(msg, from, 'item-not-found', 'cancel', deliver);
      return;
    }
    // Inviter must be in the room (XEP-0045 §7.8.1).
    final inviterOcc = room.byFullJid[from.toString()];
    if (inviterOcc == null) {
      _bounceMessageError(msg, from, 'not-acceptable', 'modify', deliver);
      return;
    }
    final inviterAff =
        room.affiliations[inviterBare] ?? MucAffiliation.none;
    final inviterIsAdmin = inviterAff == MucAffiliation.owner ||
        inviterAff == MucAffiliation.admin;
    // Members-only: only admins/owners may invite, and the invitee is
    // auto-added to the member list.
    if (room.config.membersOnly) {
      if (!inviterIsAdmin) {
        _bounceMessageError(msg, from, 'forbidden', 'auth', deliver);
        return;
      }
      final inviteeBare = parseJid(inviteeStr).bare().toString();
      final cur = room.affiliations[inviteeBare];
      if (cur == null || cur == MucAffiliation.none) {
        room.affiliations[inviteeBare] = MucAffiliation.member;
      }
    }

    final reason = invite.getChildText('reason');
    final out = Element('message', {
      'from': roomBare,
      'to': inviteeStr,
    });
    final x = out.c('x', {'xmlns': nsMucUser});
    final inv = x.c('invite', {'from': inviterBare});
    if (reason != null && reason.isNotEmpty) {
      inv.c('reason').t(reason);
    }
    if (room.config.password != null) {
      x.c('password').t(room.config.password!);
    }
    // XEP-0249 direct-invitation hint as a courtesy.
    out.c('x', {
      'xmlns': nsXConference,
      'jid': roomBare,
      if (room.config.password != null) 'password': room.config.password!,
      if (reason != null && reason.isNotEmpty) 'reason': reason,
    });
    final bodyText =
        '$inviterBare has invited you to the room $roomBare'
        '${reason != null && reason.isNotEmpty ? ' ($reason)' : ''}';
    out.c('body').t(bodyText);
    deliver(parseJid(inviteeStr), out);
  }

  void _handleDecline(
    Element msg,
    JID from,
    JID toJid,
    Element decline,
    void Function(JID, Element) deliver,
  ) {
    final roomBare = toJid.bare().toString();
    final room = _rooms[roomBare];
    if (room == null) {
      _bounceMessageError(msg, from, 'item-not-found', 'cancel', deliver);
      return;
    }
    final targetStr = decline.attrs['to'];
    if (targetStr == null || targetStr.isEmpty) {
      _bounceMessageError(msg, from, 'bad-request', 'modify', deliver);
      return;
    }
    final reason = decline.getChildText('reason');
    final out = Element('message', {
      'from': roomBare,
      'to': targetStr,
    });
    final x = out.c('x', {'xmlns': nsMucUser});
    final dec = x.c('decline', {'from': from.bare().toString()});
    if (reason != null && reason.isNotEmpty) {
      dec.c('reason').t(reason);
    }
    deliver(parseJid(targetStr), out);
  }

  void _bounceMessageError(
    Element original,
    JID from,
    String condition,
    String errType,
    void Function(JID, Element) deliver,
  ) {
    final err = Element('message', {
      'from': original.attrs['to'] ?? '',
      'to': from.toString(),
      'type': 'error',
      if (original.attrs['id'] != null) 'id': original.attrs['id']!,
    });
    err.c('error', {'type': errType}).c(condition, {'xmlns': nsStanzas});
    deliver(from, err);
  }

  // ====================================================================
  // Leave
  // ====================================================================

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
    x.c('item', {
      'affiliation': MucAffiliation.none,
      'role': MucRole.none,
    });
    x.c('status', {'code': '110'});
    if (status != null) unav.c('status').t(status);
    unav.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
    deliver(occupant.fullJid, unav);
    for (final o in room.byNick.values) {
      final p = Element('presence', {
        'from': '$roomBare/${occupant.nick}',
        'to': o.fullJid.toString(),
        'type': 'unavailable',
      });
      p.c('x', {'xmlns': nsMucUser}).c('item', {
        'affiliation': MucAffiliation.none,
        'role': MucRole.none,
      });
      if (status != null) p.c('status').t(status);
      p.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupant.occupantId});
      deliver(o.fullJid, p);
    }
    if (room.byNick.isEmpty && !room.config.persistent) {
      _rooms.remove(roomBare);
    }
  }

  // ====================================================================
  // Helpers
  // ====================================================================

  void _stampHats(Element p, String roomBare, _Occupant occupant) {
    final fromStatic = _hats['$roomBare/${occupant.nick}'] ?? const <Hat>[];
    final fromDynamic = _dynamicHats[roomBare]
            ?[occupant.fullJid.bare().toString()] ??
        const <Hat>[];
    if (fromStatic.isEmpty && fromDynamic.isEmpty) return;
    final seen = <String>{};
    final merged = <Hat>[];
    for (final h in [...fromStatic, ...fromDynamic]) {
      if (seen.add(h.uri)) merged.add(h);
    }
    final h = p.c('hats', {'xmlns': nsHats});
    for (final entry in merged) {
      final attrs = <String, String>{'uri': entry.uri};
      if (entry.title != null) attrs['title'] = entry.title!;
      h.c('hat', attrs);
    }
  }

  /// Build a groupchat reflection of [src] with `from`/`to` rewritten and
  /// the server's `<occupant-id/>` (XEP-0421) replacing whatever the
  /// sender attached. All other children — body, chat-state, origin-id,
  /// stanza-id, fallback, reply, retract, reactions, custom payloads —
  /// are preserved verbatim so receivers see exactly what the author
  /// composed. Used both for live broadcast and for the MAM-archived
  /// canonical form (call with `to: null`).
  Element _cloneMessageForReflection(
    Element src, {
    required String from,
    required String? to,
    required String occupantId,
  }) {
    final attrs = <String, String>{
      'from': from,
      'type': 'groupchat',
    };
    if (to != null) attrs['to'] = to;
    if (src.attrs['id'] != null) attrs['id'] = src.attrs['id']!;
    final out = Element('message', attrs);
    for (final c in src.children) {
      if (c is Element) {
        // Strip XEP-0421 client-set <occupant-id/> to prevent spoofing;
        // we stamp our own canonical id below.
        if (c.name == 'occupant-id' && c.getNS() == nsOccupantId) continue;
        out.appendChild(_deepClone(c));
      } else if (c is String) {
        out.t(c);
      }
    }
    out.c('occupant-id', {'xmlns': nsOccupantId, 'id': occupantId});
    return out;
  }

  void _formField(
    Element x,
    String varName,
    String value, {
    bool hidden = false,
    String? ftype,
  }) {
    final attrs = <String, String>{'var': varName};
    if (hidden) attrs['type'] = 'hidden';
    if (!hidden && ftype != null) attrs['type'] = ftype;
    final f = x.c('field', attrs);
    f.c('value').t(value);
  }

  void _sendIqResult(
    JID toJid,
    JID from,
    String id,
    void Function(JID, Element) deliver,
  ) {
    final iq = Element('iq', {
      'from': toJid.bare().toString(),
      'to': from.toString(),
      'id': id,
      'type': 'result',
    });
    deliver(from, iq);
  }

  void _sendIqError(
    JID toJid,
    JID from,
    String id,
    String condition,
    String etype,
    void Function(JID, Element) deliver,
  ) {
    final iq = Element('iq', {
      'from': toJid.toString(),
      'to': from.toString(),
      'id': id,
      'type': 'error',
    });
    iq
        .c('error', {'type': etype})
        .c(condition, {'xmlns': nsStanzas});
    deliver(from, iq);
  }
}

// ---------------------------------------------------------------------------

class _Room {
  _Room(this.bareJid, this.config);
  final String bareJid;
  MucRoomConfig config;

  final Map<String, _Occupant> byNick = {};
  final Map<String, _Occupant> byFullJid = {};
  final Map<String, String> affiliations = {};

  /// XEP-0045 §7.10 reserved nicknames: bareJid → nick.
  final Map<String, String> reservedNicks = {};

  /// Reverse lookup: which bareJid owns [nick] (case-sensitive)?
  String? reservedNickOwner(String nick) {
    for (final e in reservedNicks.entries) {
      if (e.value == nick) return e.key;
    }
    return null;
  }

  String subject = '';
  String? subjectFrom;
  DateTime? subjectSetAt;

  /// XEP-0486 MUC avatars: server-side storage of the room's avatar
  /// data + metadata items (PEP-style, but addressed to the room JID).
  /// Both are nullable until an owner publishes via
  /// `<pubsub xmlns=...>publish</pubsub>` to the room.
  Element? avatarData;
  String avatarDataItemId = 'current';
  Element? avatarMetadata;
  String avatarMetadataItemId = 'current';

  final List<_Archived> history = [];

  final List<_MucMamEntry> mamArchive = [];
  int _mamSeq = 0;

  void pushMam({
    required String senderBare,
    required Element stanza,
  }) {
    final id = 'mucmam-${++_mamSeq}';
    mamArchive.add(_MucMamEntry(
      id: id,
      at: DateTime.now().toUtc(),
      senderBare: senderBare,
      stanza: stanza,
    ));
    while (mamArchive.length > config.maxMamMessages) {
      mamArchive.removeAt(0);
    }
  }

  void pushHistory({
    required String nick,
    String? body,
    required String occupantId,
  }) {
    history.add(_Archived(
      at: DateTime.now().toUtc(),
      nick: nick,
      body: body,
      occupantId: occupantId,
    ));
    while (history.length > config.maxHistoryMessages) {
      history.removeAt(0);
    }
  }
}

class _Occupant {
  _Occupant({
    required this.nick,
    required this.fullJid,
    String? occupantId,
  }) : occupantId = occupantId ?? _genOccupantId();
  final String nick;
  final JID fullJid;
  final String occupantId;

  /// XEP-0045 role assigned for the duration of this session. Mutated
  /// by moderator role-change IQs (grant/revoke voice, moderator, etc.).
  String role = MucRole.participant;

  static int _seq = 0;
  static String _genOccupantId() {
    final n = ++_seq;
    final t = DateTime.now().microsecondsSinceEpoch;
    return 'oc-${t.toRadixString(16)}-${n.toRadixString(16)}';
  }
}

class _Archived {
  _Archived({
    required this.at,
    required this.nick,
    required this.body,
    required this.occupantId,
  });
  final DateTime at;
  final String nick;
  final String? body;
  final String occupantId;
}

class _MucMamEntry {
  _MucMamEntry({
    required this.id,
    required this.at,
    required this.senderBare,
    required this.stanza,
  });
  final String id;
  final DateTime at;
  final String senderBare;
  final Element stanza;
}
