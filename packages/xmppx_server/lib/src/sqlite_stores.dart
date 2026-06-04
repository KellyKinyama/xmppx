import 'dart:convert';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'block_store.dart';
import 'message_archive.dart';
import 'offline_store.dart';
import 'pending_subscriptions_store.dart';
import 'private_xml_store.dart';
import 'roster_store.dart';
import 'user_store.dart';
import 'vcard_store.dart';

/// Bundle of SQLite-backed persistence for every server store.
///
/// Open one of these and hand the individual store views to the
/// matching `Server(...)` constructor arguments. All stores share a
/// single [Database] and synchronous SQLite calls; the public store
/// APIs remain synchronous so they can drop into the existing
/// in-memory call sites.
class SqliteStores {
  SqliteStores._(this._db) {
    _init();
  }

  /// Open a database file at [path], creating it if missing.
  factory SqliteStores.open(String path) => SqliteStores._(sqlite3.open(path));

  /// Open an ephemeral in-memory database (one per call).
  factory SqliteStores.openInMemory() => SqliteStores._(sqlite3.openInMemory());

  final Database _db;

  late final UserStore users = _SqliteUserStore(_db);
  late final RosterStore rosters = _SqliteRosterStore(_db);
  late final OfflineStore offline = _SqliteOfflineStore(_db);
  late final VCardStore vcards = _SqliteVCardStore(_db);
  late final MessageArchive archive = _SqliteArchive(_db);
  late final BlockStore blocks = _SqliteBlockStore(_db);
  late final PrivateXmlStore privateXml = _SqlitePrivateXmlStore(_db);
  late final PendingSubscriptionsStore pendingSubscriptions =
      _SqlitePendingSubscriptionsStore(_db);

  /// Release the SQLite handle. Stores become unusable after this.
  void close() => _db.dispose();

  void _init() {
    _db.execute('PRAGMA journal_mode = WAL;');
    _db.execute('PRAGMA foreign_keys = ON;');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS users (
        user TEXT PRIMARY KEY,
        password TEXT NOT NULL,
        fast_token TEXT
      );
      CREATE TABLE IF NOT EXISTS roster (
        owner TEXT NOT NULL,
        contact TEXT NOT NULL,
        name TEXT,
        subscription TEXT NOT NULL,
        groups TEXT NOT NULL DEFAULT '',
        PRIMARY KEY(owner, contact)
      );
      CREATE TABLE IF NOT EXISTS roster_ver (
        owner TEXT PRIMARY KEY,
        ver INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS offline (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner TEXT NOT NULL,
        xml TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_offline_owner ON offline(owner, id);
      CREATE TABLE IF NOT EXISTS vcards (
        owner TEXT PRIMARY KEY,
        xml TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS mam (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner TEXT NOT NULL,
        from_bare TEXT NOT NULL,
        to_bare TEXT NOT NULL,
        ts INTEGER NOT NULL,
        xml TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_mam_owner ON mam(owner, id);
      CREATE TABLE IF NOT EXISTS blocks (
        owner TEXT NOT NULL,
        target TEXT NOT NULL,
        PRIMARY KEY(owner, target)
      );
      CREATE TABLE IF NOT EXISTS private_xml (
        owner TEXT NOT NULL,
        name TEXT NOT NULL,
        xmlns TEXT NOT NULL,
        xml TEXT NOT NULL,
        PRIMARY KEY(owner, name, xmlns)
      );
      CREATE TABLE IF NOT EXISTS pending_subscriptions (
        contact TEXT NOT NULL,
        requester TEXT NOT NULL,
        PRIMARY KEY(contact, requester)
      );
    ''');

    // Idempotent column adds for upgrades from earlier schemas.
    final rosterCols = _db
        .select('PRAGMA table_info(roster)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!rosterCols.contains('ask_subscribe')) {
      _db.execute(
        'ALTER TABLE roster ADD COLUMN ask_subscribe INTEGER NOT NULL DEFAULT 0',
      );
    }
    final mamCols = _db
        .select('PRAGMA table_info(mam)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!mamCols.contains('entry_id')) {
      _db.execute('ALTER TABLE mam ADD COLUMN entry_id TEXT');
    }
    final userCols = _db
        .select('PRAGMA table_info(users)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!userCols.contains('disabled')) {
      _db.execute(
        'ALTER TABLE users ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0',
      );
    }
  }
}

/// One-shot wrapper around the streaming [Parser]: parses a single
/// element previously serialized via [Element.toString].
Element _parseElement(String xml) {
  final p = Parser();
  Element? out;
  p.onStart = (_) {};
  p.onElement = (e) {
    out ??= e;
  };
  p.write('<r>$xml</r>');
  p.end();
  final el = out;
  if (el == null) {
    throw FormatException('SqliteStores: failed to parse stored xml: $xml');
  }
  return el;
}

// -- users ----------------------------------------------------------------

class _SqliteUserStore implements UserStore {
  _SqliteUserStore(this._db);
  final Database _db;

  @override
  bool authenticatePlain({
    required String user,
    required String password,
    required String domain,
  }) {
    if (isDisabled(user)) return false;
    final stored = lookupPassword(user);
    return stored != null && stored == password;
  }

  @override
  String? lookupPassword(String user) {
    final r = _db.select('SELECT password FROM users WHERE user = ?', [user]);
    return r.isEmpty ? null : r.first['password'] as String;
  }

  @override
  bool exists(String user) {
    final r = _db.select('SELECT 1 FROM users WHERE user = ?', [user]);
    return r.isNotEmpty;
  }

  @override
  bool register(String user, String password) {
    if (exists(user)) return false;
    _db.execute('INSERT INTO users(user, password) VALUES(?, ?)', [
      user,
      password,
    ]);
    return true;
  }

  @override
  String issueFastToken(String user) {
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    final tok = base64Url.encode(bytes);
    _db.execute('UPDATE users SET fast_token = ? WHERE user = ?', [tok, user]);
    return tok;
  }

  @override
  bool validateFastToken(String user, String token) {
    final r = _db.select('SELECT fast_token FROM users WHERE user = ?', [user]);
    if (r.isEmpty) return false;
    final stored = r.first['fast_token'] as String?;
    return stored != null && stored == token;
  }

  @override
  String? lookupFastToken(String user) {
    final r = _db.select('SELECT fast_token FROM users WHERE user = ?', [user]);
    if (r.isEmpty) return null;
    return r.first['fast_token'] as String?;
  }

  @override
  Iterable<String> listUsers() {
    final rows = _db.select('SELECT user FROM users ORDER BY user');
    return [for (final r in rows) r['user'] as String];
  }

  @override
  bool deleteUser(String user) {
    if (!exists(user)) return false;
    _db.execute('DELETE FROM users WHERE user = ?', [user]);
    return true;
  }

  @override
  bool setPassword(String user, String password) {
    if (!exists(user)) return false;
    _db.execute('UPDATE users SET password = ? WHERE user = ?',
        [password, user]);
    return true;
  }

  @override
  bool disableUser(String user) {
    if (!exists(user)) return false;
    _db.execute('UPDATE users SET disabled = 1 WHERE user = ?', [user]);
    return true;
  }

  @override
  bool reenableUser(String user) {
    if (!isDisabled(user)) return false;
    _db.execute('UPDATE users SET disabled = 0 WHERE user = ?', [user]);
    return true;
  }

  @override
  bool isDisabled(String user) {
    final r = _db.select(
        'SELECT disabled FROM users WHERE user = ?', [user]);
    if (r.isEmpty) return false;
    return (r.first['disabled'] as int? ?? 0) != 0;
  }

  @override
  Iterable<String> listDisabledUsers() {
    final rows = _db.select(
        'SELECT user FROM users WHERE disabled = 1 ORDER BY user');
    return [for (final r in rows) r['user'] as String];
  }
}

// -- roster ---------------------------------------------------------------

class _SqliteRosterStore implements RosterStore {
  _SqliteRosterStore(this._db);
  final Database _db;

  RosterItem _rowToItem(Row r) {
    final groups = (r['groups'] as String);
    return RosterItem(
      jid: parseJid(r['contact'] as String),
      name: r['name'] as String?,
      subscription: SubscriptionWire.parse(r['subscription'] as String),
      askSubscribe: (r['ask_subscribe'] as int? ?? 0) != 0,
      groups: groups.isEmpty ? const <String>[] : groups.split('\n'),
    );
  }

  @override
  List<RosterItem> get(String ownerBare) {
    final rows = _db.select(
      'SELECT contact, name, subscription, groups, ask_subscribe '
      'FROM roster WHERE owner = ?',
      [ownerBare],
    );
    return rows.map(_rowToItem).toList();
  }

  @override
  RosterItem? getItem(String ownerBare, String contactBare) {
    final rows = _db.select(
      'SELECT contact, name, subscription, groups, ask_subscribe FROM roster '
      'WHERE owner = ? AND contact = ?',
      [ownerBare, contactBare],
    );
    return rows.isEmpty ? null : _rowToItem(rows.first);
  }

  @override
  void put(String ownerBare, RosterItem item) {
    final contact = item.jid.bare().toString();
    _db.execute(
      'INSERT INTO roster(owner, contact, name, subscription, groups, ask_subscribe) '
      'VALUES(?,?,?,?,?,?) '
      'ON CONFLICT(owner, contact) DO UPDATE SET '
      'name = excluded.name, '
      'subscription = excluded.subscription, '
      'groups = excluded.groups, '
      'ask_subscribe = excluded.ask_subscribe',
      [
        ownerBare,
        contact,
        item.name,
        item.subscription.wire,
        item.groups.join('\n'),
        item.askSubscribe ? 1 : 0,
      ],
    );
    _bumpVer(ownerBare);
  }

  @override
  bool remove(String ownerBare, String contactBare) {
    _db.execute('DELETE FROM roster WHERE owner = ? AND contact = ?', [
      ownerBare,
      contactBare,
    ]);
    final removed = _db.updatedRows > 0;
    if (removed) _bumpVer(ownerBare);
    return removed;
  }

  @override
  String version(String ownerBare) {
    final r = _db.select('SELECT ver FROM roster_ver WHERE owner = ?', [
      ownerBare,
    ]);
    return r.isEmpty ? '0' : (r.first['ver'] as int).toString();
  }

  void _bumpVer(String ownerBare) {
    _db.execute(
      'INSERT INTO roster_ver(owner, ver) VALUES(?, 1) '
      'ON CONFLICT(owner) DO UPDATE SET ver = ver + 1',
      [ownerBare],
    );
  }
}

// -- offline --------------------------------------------------------------

class _SqliteOfflineStore implements OfflineStore {
  _SqliteOfflineStore(this._db);
  final Database _db;

  @override
  void enqueue(String bareJid, Element message) {
    _stampDelay(message);
    _db.execute('INSERT INTO offline(owner, xml) VALUES(?, ?)', [
      bareJid,
      message.toString(),
    ]);
  }

  @override
  List<Element> drain(String bareJid) {
    final rows = _db.select(
      'SELECT id, xml FROM offline WHERE owner = ? ORDER BY id ASC',
      [bareJid],
    );
    if (rows.isEmpty) return const [];
    _db.execute('DELETE FROM offline WHERE owner = ?', [bareJid]);
    return rows.map((r) => _parseElement(r['xml'] as String)).toList();
  }

  @override
  void clear(String bareJid) {
    _db.execute('DELETE FROM offline WHERE owner = ?', [bareJid]);
  }

  static void _stampDelay(Element msg) {
    // Mirror _InMemoryOfflineStore's XEP-0203 stamping.
    if (msg.getChild('delay', 'urn:xmpp:delay') != null) return;
    msg.c('delay', {
      'xmlns': 'urn:xmpp:delay',
      'stamp': DateTime.now().toUtc().toIso8601String(),
    });
  }
}

// -- vCards ---------------------------------------------------------------

class _SqliteVCardStore implements VCardStore {
  _SqliteVCardStore(this._db);
  final Database _db;

  @override
  Element? get(String bareJid) {
    final r = _db.select('SELECT xml FROM vcards WHERE owner = ?', [bareJid]);
    if (r.isEmpty) return null;
    return _parseElement(r.first['xml'] as String);
  }

  @override
  void put(String bareJid, Element vcard) {
    _db.execute(
      'INSERT INTO vcards(owner, xml) VALUES(?, ?) '
      'ON CONFLICT(owner) DO UPDATE SET xml = excluded.xml',
      [bareJid, vcard.toString()],
    );
  }
}

// -- MAM ------------------------------------------------------------------

class _SqliteArchive implements MessageArchive {
  _SqliteArchive(this._db);
  final Database _db;

  @override
  void archive({
    required String fromBare,
    required String toBare,
    required Element stanza,
    String? id,
  }) {
    final xml = stanza.toString();
    final ts = DateTime.now().toUtc().millisecondsSinceEpoch;
    _db.execute(
      'INSERT INTO mam(owner, from_bare, to_bare, ts, xml, entry_id) '
      'VALUES(?,?,?,?,?,?)',
      [fromBare, fromBare, toBare, ts, xml, id],
    );
    if (toBare != fromBare) {
      _db.execute(
        'INSERT INTO mam(owner, from_bare, to_bare, ts, xml, entry_id) '
        'VALUES(?,?,?,?,?,?)',
        [toBare, fromBare, toBare, ts, xml, id],
      );
    }
  }

  @override
  List<ArchivedMessage> query({required String ownerBare, String? withBare}) {
    final sql = withBare == null
        ? 'SELECT id, entry_id, from_bare, to_bare, ts, xml FROM mam '
              'WHERE owner = ? ORDER BY id ASC'
        : 'SELECT id, entry_id, from_bare, to_bare, ts, xml FROM mam '
              'WHERE owner = ? AND (from_bare = ? OR to_bare = ?) '
              'ORDER BY id ASC';
    final params = withBare == null
        ? <Object?>[ownerBare]
        : <Object?>[ownerBare, withBare, withBare];
    final rows = _db.select(sql, params);
    return rows
        .map(
          (r) => ArchivedMessage(
            id: (r['entry_id'] as String?) ?? 'mam-${r['id']}',
            timestamp: DateTime.fromMillisecondsSinceEpoch(
              r['ts'] as int,
              isUtc: true,
            ),
            fromBare: r['from_bare'] as String,
            toBare: r['to_bare'] as String,
            stanza: _parseElement(r['xml'] as String),
          ),
        )
        .toList(growable: false);
  }
}

// -- blocks ---------------------------------------------------------------

class _SqliteBlockStore implements BlockStore {
  _SqliteBlockStore(this._db);
  final Database _db;

  @override
  Set<String> list(String ownerBare) {
    final rows = _db.select('SELECT target FROM blocks WHERE owner = ?', [
      ownerBare,
    ]);
    return rows.map((r) => r['target'] as String).toSet();
  }

  @override
  Set<String> block(String ownerBare, Iterable<String> targets) {
    final added = <String>{};
    for (final t in targets) {
      _db.execute('INSERT OR IGNORE INTO blocks(owner, target) VALUES(?, ?)', [
        ownerBare,
        t,
      ]);
      if (_db.updatedRows > 0) added.add(t);
    }
    return added;
  }

  @override
  Set<String> unblock(String ownerBare, Iterable<String> targets) {
    final list = targets.toList();
    if (list.isEmpty) {
      final all = this.list(ownerBare);
      _db.execute('DELETE FROM blocks WHERE owner = ?', [ownerBare]);
      return all;
    }
    final removed = <String>{};
    for (final t in list) {
      _db.execute('DELETE FROM blocks WHERE owner = ? AND target = ?', [
        ownerBare,
        t,
      ]);
      if (_db.updatedRows > 0) removed.add(t);
    }
    return removed;
  }

  @override
  bool isBlocked(String ownerBare, String target) {
    final r = _db.select(
      'SELECT 1 FROM blocks WHERE owner = ? AND target = ?',
      [ownerBare, target],
    );
    return r.isNotEmpty;
  }
}

// -- private XML (XEP-0049) ----------------------------------------------

class _SqlitePrivateXmlStore implements PrivateXmlStore {
  _SqlitePrivateXmlStore(this._db);
  final Database _db;

  @override
  Element? get(String bareJid, String name, String xmlns) {
    final r = _db.select(
      'SELECT xml FROM private_xml WHERE owner = ? AND name = ? AND xmlns = ?',
      [bareJid, name, xmlns],
    );
    if (r.isEmpty) return null;
    return _parseElement(r.first['xml'] as String);
  }

  @override
  void put(String bareJid, Element item) {
    final xmlns = item.attrs['xmlns'] ?? '';
    _db.execute(
      'INSERT INTO private_xml(owner, name, xmlns, xml) VALUES(?,?,?,?) '
      'ON CONFLICT(owner, name, xmlns) DO UPDATE SET xml = excluded.xml',
      [bareJid, item.name, xmlns, item.toString()],
    );
  }
}

// -- pending subscriptions -----------------------------------------------

class _SqlitePendingSubscriptionsStore implements PendingSubscriptionsStore {
  _SqlitePendingSubscriptionsStore(this._db);
  final Database _db;

  @override
  void add(String contactBare, String requesterBare) {
    _db.execute(
      'INSERT OR IGNORE INTO pending_subscriptions(contact, requester) '
      'VALUES(?,?)',
      [contactBare, requesterBare],
    );
  }

  @override
  void remove(String contactBare, String requesterBare) {
    _db.execute(
      'DELETE FROM pending_subscriptions WHERE contact = ? AND requester = ?',
      [contactBare, requesterBare],
    );
  }

  @override
  List<String> pending(String contactBare) {
    final r = _db.select(
      'SELECT requester FROM pending_subscriptions WHERE contact = ? '
      'ORDER BY rowid',
      [contactBare],
    );
    return [for (final row in r) row['requester'] as String];
  }
}
