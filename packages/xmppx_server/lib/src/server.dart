import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_connection_tcp/xmppx_connection_tcp.dart';
import 'package:xmppx_error/xmppx_error.dart' show stanzaErrorReply;
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'namespaces.dart';
import 'block_store.dart';
import 'entity_caps.dart';
import 'message_archive.dart';
import 'metrics.dart';
import 'audit.dart';
import 'muc_service.dart';
import 'offline_store.dart';
import 'pending_subscriptions_store.dart';
import 'pep_store.dart';
import 'private_xml_store.dart';
import 'remote_router.dart';
import 'roster_store.dart';
import 'server_stream.dart';
import 'shared_roster_store.dart';
import 'socks5_proxy.dart';
import 'user_store.dart';
import 'vcard_store.dart';
import 'xmpp_component.dart';

/// XEP-0231 Bits of Binary blob: a small inline binary attachment
/// addressable by content-id (cid).
class BobBlob {
  const BobBlob({required this.type, required this.base64, this.maxAge});

  /// IANA media type, e.g. `image/png`.
  final String type;

  /// Base64-encoded payload (no whitespace).
  final String base64;

  /// Optional cache lifetime in seconds.
  final int? maxAge;
}

/// XEP-0050 Ad-Hoc Command. Identified by [node]. Most commands are
/// single-step: supply [execute], return an optional payload, the
/// server replies `status='completed'`. Multi-stage commands supply
/// [executeStaged] instead and return an [AdHocResult]; the server
/// then mints a `sessionid` on the first stage and threads it through
/// subsequent IQs (action='next'/'prev'/'complete'/'cancel') so the
/// handler can drive a wizard.
class AdHocCommand {
  const AdHocCommand({
    required this.node,
    required this.name,
    this.execute,
    this.executeStaged,
    this.adminOnly = false,
  }) : assert(
         execute != null || executeStaged != null,
         'AdHocCommand needs either execute or executeStaged',
       );
  final String node;
  final String name;
  final Element? Function(JID requester, Element command)? execute;
  final AdHocResult Function(
    JID requester,
    Element command,
    String? action,
    String? sessionId,
  )?
  executeStaged;

  /// When true, only requesters whose bare JID is in [Server.admins]
  /// may execute this command; others get
  /// `<error type='auth'><forbidden/></error>` (XEP-0133 §3).
  final bool adminOnly;
}

/// XEP-0050 multi-stage result. Use [AdHocResult.executing] to keep
/// the session alive and instruct the client which actions are valid
/// next (`actions` defaults to `['complete']`). Use
/// [AdHocResult.completed] for the final stage. Use
/// [AdHocResult.canceled] when the user aborts.
class AdHocResult {
  AdHocResult.executing({
    this.payload,
    this.noteType,
    this.noteText,
    this.actions = const ['complete'],
    this.defaultAction = 'next',
  }) : status = 'executing';
  AdHocResult.completed({this.payload, this.noteType, this.noteText})
    : status = 'completed',
      actions = const [],
      defaultAction = null;
  AdHocResult.canceled({this.noteType, this.noteText})
    : status = 'canceled',
      payload = null,
      actions = const [],
      defaultAction = null;
  final String status;
  final Element? payload;
  final String? noteType;
  final String? noteText;
  final List<String> actions;
  final String? defaultAction;
}

class _AdHocSession {
  _AdHocSession({required this.node, required this.requester})
    : createdAt = DateTime.now();
  final String node;
  final String requester;
  final DateTime createdAt;
}

/// Minimal XMPP server: listens on a TCP port, accepts client streams,
/// PLAIN-authenticates against [userStore], binds resources, and routes
/// stanzas between locally-bound sessions.
///
/// Built-in handlers:
///   * iq `urn:xmpp:ping` (XEP-0199)        → empty `<iq type='result'/>`
///   * iq `http://jabber.org/protocol/disco#info` (XEP-0030)
///                                          → identity + features
///   * iq `jabber:iq:roster` get/set/remove → RFC 6121 §2 (in-memory),
///                                            with roster pushes
///   * presence: directed → routed; undirected → broadcast to user's
///                                            other bound resources +
///                                            cached as "last presence"
class Server {
  Server({
    required this.domain,
    required this.userStore,
    RosterStore? rosterStore,
    OfflineStore? offlineStore,
    VCardStore? vcardStore,
    PrivateXmlStore? privateXmlStore,
    PepStore? pepStore,
    MessageArchive? archive,
    BlockStore? blockStore,
    PendingSubscriptionsStore? pendingSubscriptionsStore,
    MucService? mucService,
    Socks5ProxyService? socks5Proxy,
    List<XmppComponent>? components,
    SharedRosterStore? sharedRoster,
    SecurityContext? tlsContext,
    bool tlsRequired = true,
    String identityName = 'xmppx',
    String identityCategory = 'server',
    String identityType = 'im',
    String capsNode = 'https://github.com/xmppx/xmppx',
    String softwareName = 'xmppx',
    String softwareVersion = '0.1.0',
    String? softwareOs,
    Map<String, List<String>>? contactAddresses,
    List<Map<String, String>>? externalServices,
    Map<String, BobBlob>? bobBlobs,
    List<AdHocCommand>? adHocCommands,
    Set<String>? admins,
    this.inBandRegistration = false,
    this.allowAnonymous = false,
    this.maxStanzaSize = 262144,
    this.maxConnections = 2000,
    this.maxConnectionsPerIp = 50,
    this.maxAuthFailuresPerIp = 10,
    this.authFailureWindow = const Duration(minutes: 1),
    this.maxAcceptsPerIp = 60,
    this.acceptWindow = const Duration(minutes: 1),
    this.maxSubscriptionsPerSender = 30,
    this.subscriptionWindow = const Duration(minutes: 1),
    this.smAckRequestInterval = Duration.zero,
    this.smAckTimeout = const Duration(seconds: 30),
    this.redirectPolicy,
    this.clusterRouter,
    this.auditSink,
  }) : rosterStore = rosterStore ?? RosterStore.inMemory(),
       offlineStore = offlineStore ?? OfflineStore.inMemory(),
       vcardStore = vcardStore ?? VCardStore.inMemory(),
       privateXmlStore = privateXmlStore ?? PrivateXmlStore.inMemory(),
       pepStore = pepStore ?? PepStore.inMemory(),
       archive = archive ?? MessageArchive.inMemory(),
       blockStore = blockStore ?? BlockStore.inMemory(),
       pendingSubscriptionsStore =
           pendingSubscriptionsStore ?? PendingSubscriptionsStore.inMemory(),
       mucService = mucService,
       socks5Proxy = socks5Proxy,
       _components = {
         for (final c in components ?? const <XmppComponent>[]) c.host: c,
       },
       sharedRoster = sharedRoster ?? SharedRosterStore.inMemory(),
       tlsContext = tlsContext,
       tlsRequired = tlsRequired,
       _identityName = identityName,
       _identityCategory = identityCategory,
       _identityType = identityType,
       _capsNode = capsNode,
       _softwareName = softwareName,
       _softwareVersion = softwareVersion,
       _softwareOs = softwareOs ?? Platform.operatingSystem,
       _contactAddresses = contactAddresses ?? const {},
       _externalServices = externalServices ?? const [],
       _bobBlobs = bobBlobs ?? const {},
       _adHocCommands = {
         for (final c in adHocCommands ?? const <AdHocCommand>[]) c.node: c,
       },
       admins = admins ?? const <String>{},
       _startedAt = DateTime.now() {
    // XEP-0133 built-in admin commands. Registered unconditionally so
    // they appear in disco#items for admins regardless of whether the
    // operator passed a user-supplied AdHoc list, but each is gated by
    // adminOnly + the `admins` set at dispatch time.
    for (final c in _builtinAdminCommands()) {
      _adHocCommands.putIfAbsent(c.node, () => c);
    }
    events.on('drop', (_, [__]) => metrics.recordDrop());
    events.on('rate-limit', (_, [__]) => metrics.recordRateLimit());
    events.on('log', (_, [__]) => metrics.recordLog());
    final sink = auditSink;
    if (sink != null) {
      for (final type in const [
        'session-bound',
        'session-unbound',
        'drop',
        'log',
        'rate-limit',
        'accept-rate-limit',
        'auth-throttle',
        'subscribe-throttle',
        'amp-drop',
        'sasl2-user-agent',
        'shutdown',
        'restart',
      ]) {
        events.on(type, (Object? payload, [Object? _]) {
          sink.record(
            AuditEvent(
              timestamp: DateTime.now().toUtc(),
              type: type,
              data: payload?.toString(),
            ),
          );
        });
      }
    }
  }

  final String domain;
  final UserStore userStore;
  final RosterStore rosterStore;
  final OfflineStore offlineStore;
  final VCardStore vcardStore;
  final PrivateXmlStore privateXmlStore;
  final PepStore pepStore;
  final MessageArchive archive;
  final BlockStore blockStore;
  final PendingSubscriptionsStore pendingSubscriptionsStore;
  final MucService? mucService;

  /// XEP-0065 SOCKS5 Bytestreams proxy (optional). When provided, the
  /// server routes stanzas addressed to its [Socks5ProxyService.host]
  /// subdomain into the proxy and advertises it on the parent
  /// disco#items reply.
  final Socks5ProxyService? socks5Proxy;
  final Map<String, XmppComponent> _components;

  /// Openfire-style shared roster groups: every member of a group is
  /// virtually rostered with [Subscription.both] to every other member.
  final SharedRosterStore sharedRoster;

  /// Optional cluster bridge. When set, stanzas addressed to a bare JID
  /// that has no local sessions are offered to [clusterRouter] for
  /// forwarding to a peer node before falling back to offline storage.
  /// Cluster transports also subscribe to `session-bound` /
  /// `session-unbound` events on [events] to gossip presence.
  RemoteRouter? clusterRouter;

  /// Optional persistent sink for security/audit events. When set, the
  /// server forwards every named bus event to it (session lifecycle,
  /// drops, throttles, logs, lifecycle). See [AuditSink.inMemory] for a
  /// bounded ring buffer suitable for `GET /api/audit`.
  final AuditSink? auditSink;
  final SecurityContext? tlsContext;
  final bool tlsRequired;
  final bool inBandRegistration;
  final bool allowAnonymous;

  /// Soft cap (chars) on a single in-progress XML element before the
  /// connection is killed with `<policy-violation/>`. Counted as the
  /// number of UTF-8-decoded characters buffered by the parser without
  /// yet emitting a complete stanza; benign chat traffic stays well
  /// below the default 256 KB.
  final int maxStanzaSize;

  /// Hard cap on total concurrent client connections across all IPs.
  /// Excess accepts are dropped (socket destroyed) and emitted via the
  /// `rate-limit` event. Counts the live socket only — not yet-bound
  /// resources — because the goal is to bound RAM/FD usage.
  final int maxConnections;

  /// Hard cap on concurrent client connections from a single peer IP.
  /// Same drop-on-exceed semantics as [maxConnections]. Default 50 is
  /// generous enough to survive shared NAT (e.g. a phone carrier CGNAT
  /// pool reconnecting after a network blip) without breaking real
  /// users while still stopping a single host from exhausting FDs.
  final int maxConnectionsPerIp;

  /// Max failed SASL attempts allowed from a single source IP within
  /// [authFailureWindow] before further SASL is short-circuited with
  /// `<not-authorized/>` + `<stream:error><policy-violation/>`.
  /// Defaults to 10/minute — generous enough for fat-fingered users on
  /// a shared NAT but tight enough to make password-spray expensive.
  final int maxAuthFailuresPerIp;
  final Duration authFailureWindow;

  /// Max TCP accepts from a single source IP within [acceptWindow]
  /// before further accepts are short-circuited (socket destroyed +
  /// `accept-rate-limit` event). Complements [maxConnectionsPerIp]
  /// (which is a CONCURRENCY cap and lets a fast reconnect loop
  /// flap through it). Sliding-window count, same shape as the
  /// SASL throttle. Default 60/minute is generous for real users
  /// reconnecting after network blips but stops accept-flood DoS.
  final int maxAcceptsPerIp;
  final Duration acceptWindow;

  /// Sliding-window cap on RFC 6121 presence subscription stanzas
  /// (`subscribe`/`subscribed`/`unsubscribe`/`unsubscribed`) per
  /// sender bare JID within [subscriptionWindow]. Excess requests
  /// are dropped and emitted via the `subscribe-throttle` event so an
  /// abusive account can't carpet-bomb the directory with subscribe
  /// requests. Default 30/minute is generous for a real user adding
  /// contacts in bulk but stops spammers cold.
  final int maxSubscriptionsPerSender;
  final Duration subscriptionWindow;

  /// XEP-0198 server-side ack-request scheduler (C27). When > 0 the
  /// server periodically sends `<r/>` after a client enables SM and
  /// tears the stream down with `<connection-timeout/>` if no `<a/>`
  /// arrives within [smAckTimeout]. Zero (default) disables the
  /// scheduler — clients still drive SM on their own via `<r/>`.
  final Duration smAckRequestInterval;
  final Duration smAckTimeout;

  /// RFC 6120 §4.9.3.16 server-side `see-other-host` issuance.
  /// Invoked once per accepted client stream with the resolved client
  /// IP (or `null` for non-TCP transports). Returning a non-empty
  /// authority (`host` or `host:port`) causes the server to send
  /// `<stream:error><see-other-host>AUTH</see-other-host></stream:error>`
  /// immediately after the response stream header and close the
  /// connection. Returning `null` (the default `redirectPolicy == null`
  /// case) keeps the normal accept path. Typical uses: global
  /// maintenance redirect, load-balancing handoff, geo routing.
  final String? Function(String? clientIp)? redirectPolicy;

  final Map<String, int> _connsByIp = {};
  int _conns = 0;
  final Map<String, List<DateTime>> _authFailuresByIp = {};
  final Map<String, List<DateTime>> _acceptsByIp = {};
  final Map<String, List<DateTime>> _subscriptionsBySender = {};
  final String _identityName;
  final String _identityCategory;
  final String _identityType;
  final String _capsNode;
  final String _softwareName;
  final String _softwareVersion;
  final String _softwareOs;

  /// XEP-0157 contact-addresses form, keyed by field-var
  /// (e.g. 'admin-addresses', 'abuse-addresses', 'support-addresses').
  final Map<String, List<String>> _contactAddresses;

  /// XEP-0215 external services (each is a map of `<service/>` attrs:
  /// host, port, transport, type, name, username, password, ...).
  final List<Map<String, String>> _externalServices;

  /// XEP-0231 Bits of Binary blobs keyed by content-id (cid).
  final Map<String, BobBlob> _bobBlobs;

  /// XEP-0050 Ad-Hoc Commands keyed by node.
  final Map<String, AdHocCommand> _adHocCommands;
  final Map<String, _AdHocSession> _adHocSessions = {};
  int _adHocSessionSeq = 0;

  /// Bare JIDs that may execute XEP-0133 admin commands (and any
  /// user-supplied [AdHocCommand] with `adminOnly: true`). Non-admin
  /// requesters get `<forbidden/>` and admin-only commands are
  /// hidden from their `disco#items` listing on the commands node.
  final Set<String> admins;

  /// XEP-0133 §3.6 Message Of The Day. When [_motdBody] is non-empty
  /// the server sends `<message type='headline'/>` to every newly bound
  /// full JID. Managed via the #set-motd / #edit-motd / #delete-motd
  /// admin commands.
  String? _motdSubject;
  String? _motdBody;

  /// XEP-0133 §4.5/§4.6 Welcome message. Sent once per bare JID, the
  /// first time a session for that account binds, as a
  /// `<message type='headline'/>` from the server domain. Managed via
  /// the #set-welcome / #delete-welcome admin commands.
  String? _welcomeSubject;
  String? _welcomeBody;
  final Set<String> _welcomed = <String>{};

  /// XEP-0133 §4.10/§4.11 communication blacklist & whitelist.
  /// Each entry is a bare JID (`local@domain`) or a bare domain
  /// (`domain`). When [_whitelist] is non-empty it acts as an allow-list:
  /// any sender whose bare JID nor domain matches an entry is blocked.
  /// When [_whitelist] is empty, [_blacklist] acts as a deny-list.
  /// Enforced on local session bind (kick on `policy-violation`) and on
  /// every stanza arriving from a federated peer via
  /// [routeRemoteInbound].
  final Set<String> _blacklist = <String>{};
  final Set<String> _whitelist = <String>{};

  /// XEP-0379 Pre-Authenticated Roster Subscription: bare-JID-string of
  /// the token issuer keyed by token. A token is consumed (one-shot) the
  /// first time an incoming subscribe presence carries a matching
  /// `<preauth/>` for the issuer; the issuer's server then auto-replies
  /// with `<presence type='subscribed'/>` on the issuer's behalf.
  final Map<String, String> _parsTokens = <String, String>{};

  /// XEP-0455 Service Outage Status. When non-empty, the server appends
  /// a `<x xmlns='jabber:x:data' type='result'>` form with
  /// `FORM_TYPE='urn:xmpp:sos:0'` to its disco#info reply. Fields
  /// follow the spec: severity (list-single), expected_end (text-single,
  /// dateTime), message (text-multi), plan (text-multi). Managed via
  /// the admin-only #sos-set / #sos-clear ad-hoc commands.
  final Map<String, List<String>> _sosFields = <String, List<String>>{};
  final DateTime _startedAt;
  final Emitter events = Emitter();

  /// Process-lifetime counters exposed via the admin /metrics endpoint.
  /// Populated through self-subscription on [events] in the ctor body.
  final ServerMetrics metrics = ServerMetrics();

  /// `bare-JID-string → list of bound full-JID sessions`.
  final Map<String, List<ServerStream>> _sessions = {};
  final Set<ServerStream> _allStreams = {};

  /// Last broadcast presence per session, keyed by full JID string.
  final Map<String, Element> _lastPresence = {};

  /// Last logout time per bare JID, for XEP-0012 last activity queries.
  final Map<String, DateTime> _lastLogout = {};

  /// Monotonic counter for XEP-0359 stanza-id minting.
  int _sidCounter = 0;

  /// XEP-0198 §5 resumable streams keyed by SM id.
  final Map<String, ServerStream> _resumableById = {};
  final Map<String, Timer> _resumeTimers = {};
  static const Duration _resumeTimeout = Duration(seconds: 600);

  ServerSocket? _ss;
  bool get isListening => _ss != null;
  int get port => _ss?.port ?? 0;
  String get address => _ss?.address.address ?? '';

  /// When this server instance was constructed. Useful for admin uptime
  /// reporting (XEP-0012 / XEP-0157 / REST `/api/info`).
  DateTime get startedAt => _startedAt;

  /// disco#info features advertised on the server JID.
  List<String> get discoFeatures => [
    nsDiscoInfo,
    nsDiscoItems,
    nsCaps,
    nsPing,
    nsRoster,
    nsVCard,
    nsLast,
    nsPrivate,
    nsMam,
    nsBlocking,
    nsEntityTime,
    nsVersion,
    nsRsm,
    nsCarbons2,
    nsReceipts,
    nsChatStates,
    nsSid,
    nsLmc,
    nsChatMarkers,
    nsHints,
    nsForward,
    nsOfflineDelay,
    nsJingleMsg,
    nsXConference,
    nsOob,
    nsAttention,
    nsCsi,
    nsSpoiler,
    nsFallback,
    nsReactions,
    nsReply,
    nsOccupantId,
    nsIdle,
    nsEme,
    nsAddress,
    nsExtDisco,
    nsBob,
    nsRosterX,
    nsSecLabel,
    nsPush,
    nsAmp,
    nsCommands,
    nsHttpAuth,
    nsRtt,
    nsJsonContainer,
    nsVCardUpdate,
    nsJingle,
    nsJingleFt,
    nsJingleRtp,
    nsJingleIceUdp,
    nsJingleS5b,
    nsJingleIbb,
    nsPubsub,
    '$nsPubsub#publish',
    '$nsPubsub#auto-create',
    '$nsPubsub#retract-items',
    '$nsPubsub#persistent-items',
    nsBookmarks2,
    '$nsBookmarks2+notify',
    nsAvatarData,
    nsAvatarMetadata,
    '$nsAvatarMetadata+notify',
    nsMdsDisplayed,
    '$nsMdsDisplayed+notify',
    nsUserMood,
    '$nsUserMood+notify',
    nsUserActivity,
    '$nsUserActivity+notify',
    nsUserTune,
    '$nsUserTune+notify',
    nsUserLocation,
    '$nsUserLocation+notify',
    nsNotificationSettings,
    '$nsNotificationSettings+notify',
    nsFasten,
    if (inBandRegistration) nsRegister,
  ];

  /// XEP-0115 entity capabilities for this server: SHA-1 verification
  /// hash over our identity + [discoFeatures]. Stable for the server's
  /// lifetime (computed lazily on first access). Stamp on outgoing
  /// presence as `<c xmlns=nsCaps hash='sha-1' node=node ver=ver/>`.
  late final ({String hash, String ver, String node}) caps = (() {
    final r = entityCapsHash(
      identities: [
        CapsIdentity(
          category: _identityCategory,
          type: _identityType,
          name: _identityName,
        ),
      ],
      features: discoFeatures,
    );
    return (hash: r.hash, ver: r.ver, node: _capsNode);
  })();

  Iterable<ServerStream> get sessions sync* {
    for (final list in _sessions.values) {
      yield* list;
    }
  }

  Future<void> listen({String host = '0.0.0.0', int port = 5222}) async {
    if (_ss != null) {
      throw StateError('Server already listening on ${_ss!.port}');
    }
    sharedRoster.addListener(_onSharedRosterChange);
    final ss = await ServerSocket.bind(host, port);
    _ss = ss;
    ss.listen(
      _onSocket,
      onError: (Object e, StackTrace _) {
        events.emit('error', e);
      },
    );
    events.emit('listening', port);
  }

  void _onSocket(Socket socket) {
    final ip = socket.remoteAddress.address;
    if (!_ipAcceptAllowed(ip)) {
      events.emit('accept-rate-limit', ip);
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    if (_conns >= maxConnections ||
        (_connsByIp[ip] ?? 0) >= maxConnectionsPerIp) {
      events.emit('rate-limit', ip);
      try {
        socket.destroy();
      } catch (_) {}
      return;
    }
    _recordAcceptForIp(ip);
    _conns++;
    _connsByIp[ip] = (_connsByIp[ip] ?? 0) + 1;
    socket.done.whenComplete(() {
      _conns--;
      final n = (_connsByIp[ip] ?? 1) - 1;
      if (n <= 0) {
        _connsByIp.remove(ip);
      } else {
        _connsByIp[ip] = n;
      }
    });
    socket.setOption(SocketOption.tcpNoDelay, true);
    acceptTransport(TcpTransport.fromSocket(socket), clientIp: ip);
  }

  bool _ipAuthAllowed(String ip) {
    final list = _authFailuresByIp[ip];
    if (list == null) return true;
    final cutoff = DateTime.now().subtract(authFailureWindow);
    list.removeWhere((t) => t.isBefore(cutoff));
    if (list.isEmpty) _authFailuresByIp.remove(ip);
    return list.length < maxAuthFailuresPerIp;
  }

  bool _ipAcceptAllowed(String ip) {
    final list = _acceptsByIp[ip];
    if (list == null) return true;
    final cutoff = DateTime.now().subtract(acceptWindow);
    list.removeWhere((t) => t.isBefore(cutoff));
    if (list.isEmpty) {
      _acceptsByIp.remove(ip);
      return true;
    }
    return list.length < maxAcceptsPerIp;
  }

  void _recordAcceptForIp(String ip) {
    final now = DateTime.now();
    final cutoff = now.subtract(acceptWindow);
    final list = _acceptsByIp.putIfAbsent(ip, () => <DateTime>[]);
    list.removeWhere((t) => t.isBefore(cutoff));
    list.add(now);
  }

  void _recordAuthFailureForIp(String ip) {
    final now = DateTime.now();
    final cutoff = now.subtract(authFailureWindow);
    final list = _authFailuresByIp.putIfAbsent(ip, () => <DateTime>[]);
    list.removeWhere((t) => t.isBefore(cutoff));
    list.add(now);
    if (list.length >= maxAuthFailuresPerIp) {
      events.emit('auth-throttle', ip);
    }
  }

  /// Sliding-window record-and-test for the per-sender subscription
  /// throttle. Returns `true` if the request is allowed (and was
  /// recorded), `false` if [maxSubscriptionsPerSender] would be
  /// exceeded inside [subscriptionWindow].
  bool _recordSubscription(String senderBare) {
    final now = DateTime.now();
    final cutoff = now.subtract(subscriptionWindow);
    final list = _subscriptionsBySender.putIfAbsent(
      senderBare,
      () => <DateTime>[],
    );
    list.removeWhere((t) => t.isBefore(cutoff));
    if (list.length >= maxSubscriptionsPerSender) return false;
    list.add(now);
    return true;
  }

  /// Hook invoked from `_routeUnicast` when a stanza's recipient is on a
  /// non-local domain. An s2s manager assigns this; if it is `null`,
  /// remote-bound stanzas are bounced as `remote-server-not-found`.
  void Function(Element stanza, JID from)? remoteRouter;

  /// XEP-0357 hook: invoked when a chat/normal message has been enqueued
  /// in [offlineStore] because the recipient (bare JID `userBare`) has
  /// no live resources. A push manager assigns this to fan-out push
  /// notifications to registered app-servers.
  void Function(String userBare, Element stanza)? onOfflineMessage;

  /// XEP-0357 fine-grained hook: invoked once per registered push binding
  /// for an offline message. Receives the recipient bare JID, the
  /// binding (push service JID + node + optional publish-options form),
  /// and the original stanza.
  void Function(String userBare, PushBinding binding, Element stanza)?
  onPushNotification;

  /// Server-targeted IQ hook: invoked at the top of the server IQ
  /// dispatcher. Return `true` to claim the IQ (the server will not run
  /// its built-in handlers). Used by optional packages (push, MIX, ...)
  /// to graft custom server IQs without modifying this class.
  bool Function(JID from, String id, Element iq, String type)? extraServerIq;

  /// Inject a stanza that arrived from an authenticated peer s2s
  /// connection into the normal local routing pipeline. The s2s manager
  /// must only call this after the peer's `from` domain has been
  /// dialback-verified.
  void routeRemoteInbound(Element stanza, JID from) {
    // XEP-0133 §4.10/§4.11: drop stanzas from blocked peers.
    if (_isBlocked(from)) return;
    _route(stanza, from);
  }

  /// Inject a stanza into the routing pipeline as if it had arrived from
  /// [from]. Used by server-side helper components (push, archives, ...)
  /// to emit stanzas they synthesize on behalf of users or the server.
  void inject(Element stanza, JID from) {
    _route(stanza, from);
  }

  /// Attach an externally-created [Transport] (e.g. WebSocket bridge) as a
  /// new client session, with the same routing / SM / resumption wiring as
  /// a freshly-accepted TCP socket.
  ServerStream acceptTransport(Transport transport, {String? clientIp}) {
    final stream = ServerStream(
      transport: transport,
      domain: domain,
      userStore: userStore,
      onStanza: _route,
      tlsContext: tlsContext,
      tlsRequired: tlsRequired,
      inBandRegistration: inBandRegistration,
      allowAnonymous: allowAnonymous,
      resumeLookup: _lookupResumable,
      onResumed: _onResumed,
      maxStanzaSize: maxStanzaSize,
      authAllowed: clientIp == null ? null : () => _ipAuthAllowed(clientIp),
      recordAuthFailure: clientIp == null
          ? null
          : () => _recordAuthFailureForIp(clientIp),
      redirectTo: redirectPolicy?.call(clientIp),
      smAckRequestInterval: smAckRequestInterval,
      smAckTimeout: smAckTimeout,
    );
    stream.events.on('online', (Object? j, [Object? _]) {
      if (j is JID) {
        // RFC 6120 §7.7.2.2: resource conflict — replace older session.
        // If another stream is already bound to the SAME full JID, kick
        // it with <stream:error><conflict/></stream:error>. Its 'end'
        // event fires `_terminateSession` which removes it from
        // `_sessions`, so the new stream then registers cleanly.
        final bareKey = j.bare().toString();
        final jidStr = j.toString();
        final existing = _sessions[bareKey];
        if (existing != null) {
          for (final s in existing.toList()) {
            if (identical(s, stream)) continue;
            if (s.boundJid?.toString() == jidStr) {
              unawaited(s.closeWithStreamError('conflict'));
            }
          }
        }
        _sessions.putIfAbsent(bareKey, () => []).add(stream);
        events.emit('session', stream);
        events.emit('session-bound', j);
        // XEP-0133 §4.10/§4.11: enforce block list at bind.
        if (_isBlocked(j)) {
          unawaited(stream.closeWithStreamError('policy-violation'));
          return;
        }
        // XEP-0133 §3.6: deliver the current Message Of The Day to every
        // newly bound full JID, as a `<message type='headline'/>` from
        // the server domain. Skip if no MOTD configured.
        if (_motdBody != null && _motdBody!.isNotEmpty) {
          final msg = Element('message', {
            'type': 'headline',
            'from': domain,
            'to': j.toString(),
          });
          if (_motdSubject != null && _motdSubject!.isNotEmpty) {
            msg.c('subject').t(_motdSubject!);
          }
          msg.c('body').t(_motdBody!);
          _deliverToJid(j, msg);
        }
        // XEP-0133 §4.5: deliver the welcome message once per bare JID,
        // the first time any session for that account binds.
        if (_welcomeBody != null &&
            _welcomeBody!.isNotEmpty &&
            _welcomed.add(bareKey)) {
          final msg = Element('message', {
            'type': 'headline',
            'from': domain,
            'to': j.toString(),
          });
          if (_welcomeSubject != null && _welcomeSubject!.isNotEmpty) {
            msg.c('subject').t(_welcomeSubject!);
          }
          msg.c('body').t(_welcomeBody!);
          _deliverToJid(j, msg);
        }
      }
    });
    stream.events.on('resumable', (Object? id, [Object? _]) {
      if (id is String) {
        _resumableById[id] = stream;
        _resumeTimers[id] = Timer(_resumeTimeout, () {
          if (_resumableById.remove(id) != null) {
            _resumeTimers.remove(id);
            _terminateSession(stream);
          }
        });
      }
    });
    stream.events.on('end', (_, [__]) {
      _allStreams.remove(stream);
      _terminateSession(stream);
    });
    stream.events.on('sasl2-user-agent', (Object? info, [Object? _]) {
      events.emit('sasl2-user-agent', info);
    });
    _allStreams.add(stream);
    events.emit('connection', stream);
    return stream;
  }

  ServerStream? _lookupResumable(String previd, String user) {
    final s = _resumableById[previd];
    if (s == null) return null;
    if (s.boundJid?.local != user) return null;
    return s;
  }

  void _onResumed(ServerStream oldStream, ServerStream newStream) {
    final jid = oldStream.boundJid;
    if (jid != null) {
      final key = jid.bare().toString();
      final list = _sessions[key];
      if (list != null) {
        list.remove(oldStream);
        if (!list.contains(newStream)) list.add(newStream);
      } else {
        _sessions[key] = [newStream];
      }
      events.emit('session', newStream);
    }
    final id = oldStream.smId;
    if (id != null) {
      _resumableById.remove(id);
      _resumeTimers.remove(id)?.cancel();
    }
  }

  void _terminateSession(ServerStream stream) {
    final jid = stream.boundJid;
    if (jid == null) return;
    final key = jid.bare().toString();
    final wasAvailable = _lastPresence.remove(jid.toString()) != null;
    final list = _sessions[key];
    if (list != null) {
      list.remove(stream);
      if (list.isEmpty) {
        _sessions.remove(key);
        _lastLogout[key] = DateTime.now();
        events.emit('session-unbound', jid);
      }
    }
    mucService?.removeSession(jid, _deliverToJid);
    if (wasAvailable) {
      final unav = Element('presence', {
        'type': 'unavailable',
        'from': jid.toString(),
      });
      final own = _sessions[key];
      if (own != null) {
        for (final s in own) {
          unawaited(s.deliver(unav));
        }
      }
      for (final it in _effectiveRoster(key)) {
        if (it.subscription == Subscription.from ||
            it.subscription == Subscription.both) {
          _deliverToJid(it.jid, unav);
        }
      }
    }
  }

  // -- routing -------------------------------------------------------------

  void _route(Element stanza, JID from) {
    // XEP-0033: messages carrying <addresses> are expanded into one
    // copy per address. Bcc addresses are hidden from non-bcc copies
    // and from each other (each bcc recipient sees only itself).
    if (stanza.name == 'message') {
      final addrs = stanza.getChild('addresses', nsAddress);
      if (addrs != null) {
        _multicast(stanza, from, addrs);
        return;
      }
    }
    _routeUnicast(stanza, from);
  }

  void _routeUnicast(Element stanza, JID from) {
    stanza.attrs['from'] = from.toString();
    final to = stanza.attrs['to'];

    // MUC subdomain takes precedence.
    final muc = mucService;
    if (muc != null && to != null && to.isNotEmpty) {
      final toJid = parseJid(to);
      if (toJid.domain == muc.host) {
        // disco#info / disco#items on MUC host or rooms are handled here
        // (the MucService itself only deals with presence + messages).
        if (stanza.name == 'iq' && stanza.attrs['type'] == 'get') {
          final di = stanza.getChild('query', nsDiscoInfo);
          if (di != null) {
            _replyMucDiscoInfo(from, stanza, toJid);
            return;
          }
          final dit = stanza.getChild('query', nsDiscoItems);
          if (dit != null) {
            _replyMucDiscoItems(from, stanza, toJid);
            return;
          }
          if (toJid.local.isEmpty &&
              stanza.getChild('unique', nsMucUnique) != null) {
            _replyMucUnique(from, stanza, toJid);
            return;
          }
        }
        if (muc.dispatch(stanza, from, _deliverToJid)) return;
        if (stanza.name == 'iq') {
          _replyIqError(
            from,
            stanza.attrs['id'] ?? '',
            'service-unavailable',
            'cancel',
          );
        } else {
          events.emit('drop', stanza);
        }
        return;
      }
    }

    // Generic sub-domain components (XEP-0363 upload, etc.).
    if (to != null && to.isNotEmpty) {
      final toJid = parseJid(to);
      final proxy = socks5Proxy;
      if (proxy != null && toJid.domain == proxy.host) {
        if (stanza.name == 'iq' && stanza.attrs['type'] == 'get') {
          final di = stanza.getChild('query', nsDiscoInfo);
          if (di != null) {
            _replySocks5DiscoInfo(from, stanza);
            return;
          }
          final dit = stanza.getChild('query', nsDiscoItems);
          if (dit != null) {
            _replyEmptyDiscoItems(from, stanza);
            return;
          }
        }
        if (proxy.dispatch(stanza, from, _deliverToJid)) return;
        if (stanza.name == 'iq') {
          _replyIqError(
            from,
            stanza.attrs['id'] ?? '',
            'service-unavailable',
            'cancel',
          );
        } else {
          events.emit('drop', stanza);
        }
        return;
      }
      final comp = _components[toJid.domain];
      if (comp != null) {
        if (stanza.name == 'iq' && stanza.attrs['type'] == 'get') {
          final di = stanza.getChild('query', nsDiscoInfo);
          if (di != null) {
            _replyComponentDiscoInfo(from, stanza, comp);
            return;
          }
          final dit = stanza.getChild('query', nsDiscoItems);
          if (dit != null) {
            _replyComponentDiscoItems(from, stanza, comp);
            return;
          }
        }
        if (comp.dispatch(stanza, from, _deliverToJid)) return;
        if (stanza.name == 'iq') {
          _replyIqError(
            from,
            stanza.attrs['id'] ?? '',
            'service-unavailable',
            'cancel',
          );
        } else {
          events.emit('drop', stanza);
        }
        return;
      }
    }

    // Presence subscription stanzas are server-mediated even when
    // addressed to another user (RFC 6121 §3).
    if (stanza.name == 'presence') {
      final t = stanza.attrs['type'];
      if (t == 'subscribe' ||
          t == 'subscribed' ||
          t == 'unsubscribe' ||
          t == 'unsubscribed') {
        if (to != null && to.isNotEmpty) {
          _handlePresenceSubscription(stanza, from, t!);
          return;
        }
      }
      // RFC 6121 §4.3: presence probes are answered by the server on
      // behalf of the bare JID, never delivered to the contact.
      if (t == 'probe' && to != null && to.isNotEmpty) {
        _handlePresenceProbe(stanza, from);
        return;
      }
    }

    // Server-targeted: empty `to`, or `to` == server domain.
    if (to == null || to.isEmpty || to == domain) {
      // XEP-0163: a pubsub iq with no 'to' is implicitly addressed to
      // the sender's own bare JID. Rewrite and fall through so the
      // bare-user-JID pubsub interceptor below handles it.
      if (stanza.name == 'iq' &&
          (stanza.getChild('pubsub', nsPubsub) != null ||
              stanza.getChild('pubsub', nsPubsubOwner) != null)) {
        stanza.attrs['to'] = from.bare().toString();
      } else {
        _handleServerTargeted(stanza, from);
        return;
      }
    }

    final toJid = parseJid(stanza.attrs['to']!);

    // Remote domain: hand off to the s2s router if one is registered;
    // otherwise bounce so the sender doesn't think delivery succeeded.
    if (toJid.domain != domain) {
      final router = remoteRouter;
      if (router != null) {
        router(stanza, from);
      } else {
        _bounceRemoteUnreachable(stanza, from);
      }
      return;
    }

    // XEP-0191: outbound stanza from a user to one of their blocked
    // contacts is rejected (messages/iq) or silently dropped (presence).
    if (toJid.domain == domain &&
        blockStore.isBlocked(from.bare().toString(), toJid.bare().toString())) {
      if (stanza.name == 'message' || stanza.name == 'iq') {
        _bounceBlocked(from, stanza);
      } else {
        events.emit('drop', stanza);
      }
      return;
    }

    // XEP-0191: inbound stanza to a user from one of their blocked
    // contacts (different user). Messages and iqs bounce with
    // <service-unavailable/>; presence dropped.
    if (toJid.domain == domain) {
      final senderBare = from.bare().toString();
      final recipBare = toJid.bare().toString();
      if (senderBare != recipBare &&
          blockStore.isBlocked(recipBare, senderBare)) {
        if (stanza.name == 'message' || stanza.name == 'iq') {
          _bounceServiceUnavailable(from, stanza);
        } else {
          events.emit('drop', stanza);
        }
        return;
      }
    }

    // iq queries to a bare user JID for vcard/last are answered by the
    // server, not forwarded to the user (XEP-0054 §4.2, XEP-0012 §2).
    if (stanza.name == 'iq' && toJid.domain == domain) {
      final t = stanza.attrs['type'];
      if (t == 'get') {
        final vc = stanza.getChild('vCard', nsVCard);
        if (vc != null) {
          _replyVCardGet(from, stanza, toJid);
          return;
        }
        final last = stanza.getChild('query', nsLast);
        if (last != null) {
          _replyLastUser(from, stanza, toJid);
          return;
        }
      }
      // XEP-0060/0163 PEP: pubsub iqs addressed to a bare user JID are
      // handled by the server's per-user PEP node store.
      final ps = stanza.getChild('pubsub', nsPubsub);
      if (ps != null) {
        _handlePep(from, stanza, toJid, ps);
        return;
      }
      final psOwner = stanza.getChild('pubsub', nsPubsubOwner);
      if (psOwner != null) {
        _handlePep(from, stanza, toJid, psOwner);
        return;
      }
      // XEP-0030 disco against a bare user JID: list PEP nodes (items)
      // or describe a specific PEP node (info with node=).
      if (t == 'get') {
        final di = stanza.getChild('query', nsDiscoInfo);
        if (di != null && (di.attrs['node']?.isNotEmpty ?? false)) {
          _replyPepDiscoInfo(from, stanza, toJid, di.attrs['node']!);
          return;
        }
        if (di != null) {
          // XEP-0030 §4.1.4: server is authoritative for the bare JID and
          // MUST answer. Identity follows the XMPP registrar value for a
          // registered local account; features are empty (per-resource
          // features are answered by the resource itself via the full JID).
          final reply = Element('iq', {
            'type': 'result',
            'to': from.toString(),
            'from': toJid.toString(),
            'id': stanza.attrs['id'] ?? '',
          });
          reply.c('query', {'xmlns': nsDiscoInfo}).c('identity', {
            'category': 'account',
            'type': 'registered',
          });
          _deliverToJid(from, reply);
          return;
        }
        final dit = stanza.getChild('query', nsDiscoItems);
        if (dit != null && (dit.attrs['node']?.isEmpty ?? true)) {
          _replyPepDiscoItems(from, stanza, toJid);
          return;
        }
      }
    }

    // XEP-0359: stamp <stanza-id by=domain id=...> on chat/normal messages
    // before any archive or delivery so every copy carries the same id.
    if (stanza.name == 'message') {
      final mtype = stanza.attrs['type'];
      if (mtype == null || mtype == 'chat' || mtype == 'normal') {
        _stampStanzaId(stanza);
      }
    }

    // XEP-0079 Advanced Message Processing: if the message carries an
    // <amp/> directive, match each rule against the actual delivery
    // outcome and apply the first matching action. Returns true when
    // the action consumed the stanza (drop/error) and routing stops.
    if (stanza.name == 'message') {
      final amp = stanza.getChild('amp', nsAmp);
      if (amp != null && amp.attrs['status'] == null) {
        final hasLocal =
            _sessions[toJid.bare().toString()]?.isNotEmpty ?? false;
        final delivery = hasLocal ? 'direct' : 'stored';
        if (_applyAmp(stanza, from, toJid, amp, delivery)) return;
      }
    }

    final bareKey = toJid.bare().toString();
    final list = _sessions[bareKey];
    if (list == null || list.isEmpty) {
      // Cluster: try to forward to a remote node bound to this bare JID.
      final remote = clusterRouter;
      if (remote != null && remote.hasRemoteBinding(bareKey)) {
        unawaited(remote.deliver(stanza));
        return;
      }
      if (stanza.name == 'message') {
        final mtype = stanza.attrs['type'];
        final forced = _hasHint(stanza, 'store');
        if (forced || mtype == null || mtype == 'chat' || mtype == 'normal') {
          // Archive to sender's archive even though recipient is offline.
          if (!_hasHint(stanza, 'no-store') &&
              !_hasHint(stanza, 'no-permanent-store')) {
            _archiveMessage(stanza, from.bare().toString(), bareKey);
          }
          if (!_hasHint(stanza, 'no-store')) {
            offlineStore.enqueue(bareKey, stanza);
            onOfflineMessage?.call(bareKey, stanza);
            events.emit('offline', stanza);
            _firePush(bareKey, stanza);
          } else {
            events.emit('drop', stanza);
          }
          return;
        }
      }
      events.emit('drop', stanza);
      return;
    }
    if (stanza.name == 'message') {
      final mtype = stanza.attrs['type'];
      final forced = _hasHint(stanza, 'store');
      if ((forced || mtype == null || mtype == 'chat' || mtype == 'normal') &&
          !_hasHint(stanza, 'no-store') &&
          !_hasHint(stanza, 'no-permanent-store')) {
        _archiveMessage(stanza, from.bare().toString(), bareKey);
      }
    }
    if (toJid.resource.isNotEmpty) {
      for (final s in list) {
        if (s.boundJid?.resource == toJid.resource) {
          unawaited(s.deliver(stanza));
          if (stanza.name == 'message') {
            _forkCarbons(
              stanza,
              sender: from,
              recipientBare: bareKey,
              deliveredResource: toJid.resource,
            );
          }
          return;
        }
      }
      events.emit('drop', stanza);
      return;
    }
    for (final s in list) {
      unawaited(s.deliver(stanza));
    }
    if (stanza.name == 'message') {
      _forkCarbons(
        stanza,
        sender: from,
        recipientBare: bareKey,
        recipientBroadcast: true,
      );
    }
  }

  /// XEP-0079 AMP processor (deliver-condition subset).
  ///
  /// [delivery] is the actual delivery mode this server would use for
  /// this stanza: `direct` if the recipient has at least one live
  /// session, otherwise `stored` (will go to the offline queue).
  ///
  /// Iterates rules in document order and applies the first one whose
  /// `condition='deliver'` value matches [delivery]. Returns true when
  /// the action consumed the stanza (drop/error); the caller must then
  /// stop routing. Returns false when the stanza should continue (no
  /// match, or action was notify/alert which only emits a side-band
  /// notification to the sender).
  bool _applyAmp(
    Element stanza,
    JID from,
    JID to,
    Element amp,
    String delivery,
  ) {
    Element? matched;
    String? matchedAction;
    for (final r in amp.getChildren('rule').whereType<Element>()) {
      if (r.attrs['condition'] != 'deliver') continue;
      if (r.attrs['value'] != delivery) continue;
      matched = r;
      matchedAction = r.attrs['action'];
      break;
    }
    if (matched == null) return false;
    switch (matchedAction) {
      case 'drop':
        events.emit('amp-drop', stanza);
        return true;
      case 'error':
        _bounceAmpError(stanza, from, matched);
        return true;
      case 'notify':
      case 'alert':
        _emitAmpNotification(stanza, from, to, matched, matchedAction!);
        return false;
      default:
        return false;
    }
  }

  void _bounceAmpError(Element original, JID sender, Element rule) {
    final err = Element('message', {
      'type': 'error',
      'from': domain,
      'to': sender.toString(),
      if (original.attrs['id'] != null) 'id': original.attrs['id']!,
    });
    final ampCopy = err.c('amp', {
      'xmlns': nsAmp,
      'status': 'error',
      'from': sender.toString(),
      if (original.attrs['to'] != null) 'to': original.attrs['to']!,
    });
    ampCopy.appendChild(_cloneElement(rule));
    final e = err.c('error', {'type': 'modify', 'code': '500'});
    e.c('undefined-condition', {
      'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas',
    });
    final fr = e.c('failed-rules', {'xmlns': nsAmpErrors});
    fr.appendChild(_cloneElement(rule));
    _deliverToJid(sender, err);
  }

  void _emitAmpNotification(
    Element original,
    JID sender,
    JID recipient,
    Element rule,
    String status,
  ) {
    final note = Element('message', {
      'from': domain,
      'to': sender.toString(),
      if (original.attrs['id'] != null) 'id': original.attrs['id']!,
    });
    final ampCopy = note.c('amp', {
      'xmlns': nsAmp,
      'status': status,
      'from': sender.toString(),
      'to': recipient.toString(),
    });
    ampCopy.appendChild(_cloneElement(rule));
    _deliverToJid(sender, note);
  }

  /// XEP-0033 multicast expansion. For each `<address>` in [addresses],
  /// route a copy of [original] with `to` set to that address.
  /// - to/cc recipients see all to+cc entries (bcc stripped)
  /// - each bcc recipient sees only its own `<address type='bcc'/>`
  void _multicast(Element original, JID from, Element addresses) {
    final all = addresses.getChildren('address');
    final visible = all.where((a) {
      final t = a.attrs['type'];
      return t == 'to' || t == 'cc';
    }).toList();
    final bccs = all.where((a) => a.attrs['type'] == 'bcc').toList();

    Element makeCopy({String? bccTarget}) {
      final copy = _cloneElement(original);
      final addrsCopy = copy.getChild('addresses', nsAddress)!;
      addrsCopy.children.clear();
      for (final v in visible) {
        addrsCopy.appendChild(_cloneElement(v));
      }
      if (bccTarget != null) {
        addrsCopy.appendChild(
          Element('address', {'type': 'bcc', 'jid': bccTarget}),
        );
      }
      return copy;
    }

    for (final addr in visible) {
      final jid = addr.attrs['jid'];
      if (jid == null || jid.isEmpty) continue;
      final copy = makeCopy();
      copy.attrs['to'] = jid;
      _routeUnicast(copy, from);
    }
    for (final addr in bccs) {
      final jid = addr.attrs['jid'];
      if (jid == null || jid.isEmpty) continue;
      final copy = makeCopy(bccTarget: jid);
      copy.attrs['to'] = jid;
      _routeUnicast(copy, from);
    }
  }

  void _handleServerTargeted(Element stanza, JID from) {
    switch (stanza.name) {
      case 'iq':
        _handleServerIq(stanza, from);
      case 'presence':
        _handleSelfPresence(stanza, from);
      case 'message':
        events.emit('drop', stanza);
      default:
        events.emit('drop', stanza);
    }
  }

  // -- iq dispatch ---------------------------------------------------------

  void _handleServerIq(Element iq, JID from) {
    final type = iq.attrs['type'];
    final id = iq.attrs['id'] ?? '';
    if (type != 'get' && type != 'set') {
      events.emit('drop', iq);
      return;
    }

    if (extraServerIq?.call(from, id, iq, type!) == true) return;

    final discoQ = iq.getChild('query', nsDiscoInfo);
    if (discoQ != null && type == 'get') {
      _replyDiscoInfo(from, id, node: discoQ.attrs['node'], original: iq);
      return;
    }

    final discoItemsQ = iq.getChild('query', nsDiscoItems);
    if (discoItemsQ != null && type == 'get') {
      _replyDiscoItems(from, id, discoItemsQ.attrs['node']);
      return;
    }

    final ping = iq.getChild('ping', nsPing);
    if (ping != null && type == 'get') {
      _replyEmptyResult(from, id);
      return;
    }

    // XEP-0379 §4: client requests a one-shot pre-auth token from its
    // own server. We return `<query xmlns='urn:xmpp:pars:0' token='X'/>`
    // and remember `token -> issuer bare JID`.
    final parsQ = iq.getChild('query', nsPars);
    if (parsQ != null && type == 'set') {
      _mintParsToken(from, id);
      return;
    }

    final rosterQ = iq.getChild('query', nsRoster);
    if (rosterQ != null) {
      if (type == 'get') {
        _replyRoster(from, id, rosterQ);
      } else {
        _applyRosterSet(from, id, rosterQ);
      }
      return;
    }

    final vc = iq.getChild('vCard', nsVCard);
    if (vc != null) {
      if (type == 'get') {
        _replyVCardSelf(from, id);
      } else {
        _applyVCardSet(from, id, vc);
      }
      return;
    }

    final lastQ = iq.getChild('query', nsLast);
    if (lastQ != null && type == 'get') {
      _replyLastServer(from, id);
      return;
    }

    final privQ = iq.getChild('query', nsPrivate);
    if (privQ != null) {
      if (type == 'get') {
        _replyPrivateGet(from, id, privQ);
      } else {
        _applyPrivateSet(from, id, privQ);
      }
      return;
    }

    final mamQ = iq.getChild('query', nsMam);
    if (mamQ != null && type == 'set') {
      _runMamQuery(from, id, mamQ);
      return;
    }

    final timeQ = iq.getChild('time', nsEntityTime);
    if (timeQ != null && type == 'get') {
      _replyEntityTime(from, id);
      return;
    }

    final verQ = iq.getChild('query', nsVersion);
    if (verQ != null && type == 'get') {
      _replySoftwareVersion(from, id);
      return;
    }

    final blocklistQ = iq.getChild('blocklist', nsBlocking);
    if (blocklistQ != null && type == 'get') {
      _replyBlocklist(from, id);
      return;
    }
    final blockQ = iq.getChild('block', nsBlocking);
    if (blockQ != null && type == 'set') {
      _applyBlock(from, id, blockQ);
      return;
    }
    final unblockQ = iq.getChild('unblock', nsBlocking);
    if (unblockQ != null && type == 'set') {
      _applyUnblock(from, id, unblockQ);
      return;
    }

    final carbonsEnable = iq.getChild('enable', nsCarbons2);
    if (carbonsEnable != null && type == 'set') {
      _setCarbons(from, id, true);
      return;
    }
    final carbonsDisable = iq.getChild('disable', nsCarbons2);
    if (carbonsDisable != null && type == 'set') {
      _setCarbons(from, id, false);
      return;
    }

    final pushEnable = iq.getChild('enable', nsPush);
    if (pushEnable != null && type == 'set') {
      _enablePush(from, id, pushEnable);
      return;
    }
    final pushDisable = iq.getChild('disable', nsPush);
    if (pushDisable != null && type == 'set') {
      _disablePush(from, id, pushDisable);
      return;
    }

    final servicesQ = iq.getChild('services', nsExtDisco);
    if (servicesQ != null && type == 'get') {
      _replyExtServices(from, id, servicesQ.attrs['type']);
      return;
    }
    final credentialsQ = iq.getChild('credentials', nsExtDisco);
    if (credentialsQ != null && type == 'get') {
      _replyExtCredentials(from, id, credentialsQ);
      return;
    }

    final bobData = iq.getChild('data', nsBob);
    if (bobData != null && type == 'get') {
      _replyBob(from, id, bobData);
      return;
    }

    final cmd = iq.getChild('command', nsCommands);
    if (cmd != null && type == 'set') {
      _runAdHocCommand(from, id, cmd);
      return;
    }

    _replyIqError(from, id, 'service-unavailable', 'cancel');
  }

  /// XEP-0215 services reply. Optional [filterType] narrows to one
  /// type (e.g. 'stun', 'turn'). Empty list → empty `<services/>`.
  void _replyExtServices(JID to, String id, String? filterType) {
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final svcs = iq.c('services', {'xmlns': nsExtDisco});
    for (final s in _externalServices) {
      if (filterType != null && s['type'] != filterType) continue;
      svcs.c('service', Map<String, String>.from(s));
    }
    _deliverToJid(to, iq);
  }

  /// XEP-0215 credentials reply. Echoes each requested `<service/>`
  /// with credentials filled in from the configured list (matched by
  /// host+type). Unmatched requests are omitted from the reply.
  void _replyExtCredentials(JID to, String id, Element credentialsQ) {
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final out = iq.c('credentials', {'xmlns': nsExtDisco});
    for (final req in credentialsQ.getChildren('service')) {
      final host = req.attrs['host'];
      final t = req.attrs['type'];
      final match = _externalServices.firstWhere(
        (s) => s['host'] == host && s['type'] == t,
        orElse: () => const <String, String>{},
      );
      if (match.isEmpty) continue;
      out.c('service', Map<String, String>.from(match));
    }
    _deliverToJid(to, iq);
  }

  /// XEP-0231 reply: returns the configured blob, or item-not-found.
  void _replyBob(JID to, String id, Element req) {
    final cid = req.attrs['cid'];
    final blob = cid == null ? null : _bobBlobs[cid];
    if (blob == null) {
      _replyIqError(to, id, 'item-not-found', 'cancel');
      return;
    }
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final attrs = <String, String>{
      'xmlns': nsBob,
      'cid': cid!,
      'type': blob.type,
    };
    if (blob.maxAge != null) attrs['max-age'] = blob.maxAge.toString();
    iq.c('data', attrs).t(blob.base64);
    _deliverToJid(to, iq);
  }

  void _replyEmptyResult(JID to, String id) {
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    _deliverToJid(to, iq);
  }

  /// XEP-0379 §4: mint a one-shot pre-auth subscription token bound to
  /// [from]'s bare JID and reply to [id] with
  /// `<iq type='result'><query xmlns='urn:xmpp:pars:0' token='X'/></iq>`.
  void _mintParsToken(JID from, String id) {
    final bare = from.bare().toString();
    final tok = _randomToken(24);
    _parsTokens[tok] = bare;
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': from.toString(),
    });
    iq.c('query', {'xmlns': nsPars, 'token': tok});
    _deliverToJid(from, iq);
  }

  static String _randomToken(int bytes) {
    final r = Random.secure();
    final out = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      out.write(r.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }

  /// XEP-0455 §3: append the Service Outage Status form to a disco#info
  /// `<query/>` when at least one field is populated.
  void _appendSosForm(Element query) {
    if (_sosFields.isEmpty) return;
    final hasAny = _sosFields.values.any((v) => v.isNotEmpty);
    if (!hasAny) return;
    final x = query.c('x', {'xmlns': nsXData, 'type': 'result'});
    x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'}).c('value').t(nsSos);
    final ordered = _sosFields.keys.toList()..sort();
    for (final v in ordered) {
      final vs = _sosFields[v] ?? const <String>[];
      if (vs.isEmpty) continue;
      final f = x.c('field', {'var': v});
      for (final val in vs) {
        f.c('value').t(val);
      }
    }
  }

  /// XEP-0455 admin form: subject, expected_end, plan, severity. On
  /// submit, the form values replace the current SOS document; clearing
  /// individual fields by submitting an empty value is supported.
  AdHocResult _sosSet(Element cmd) {
    const sosVars = <String>['severity', 'expected_end', 'message', 'plan'];
    final submit = cmd.getChild('x', nsXData);
    if (submit == null || submit.attrs['type'] != 'submit') {
      final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
      form.c('title').t('Setting the Service Outage Status');
      form
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsSos);
      final sev = form.c('field', {
        'var': 'severity',
        'type': 'list-single',
        'label': 'Severity',
      });
      for (final s in const ['critical', 'major', 'minor', 'maintenance']) {
        sev.c('option', {'label': s}).c('value').t(s);
      }
      final current = _sosFields['severity']?.firstOrNull;
      if (current != null) sev.c('value').t(current);
      final end = form.c('field', {
        'var': 'expected_end',
        'type': 'text-single',
        'label': 'Expected end (ISO-8601 dateTime, e.g. 2026-06-04T18:00Z)',
      });
      final endCur = _sosFields['expected_end']?.firstOrNull;
      if (endCur != null) end.c('value').t(endCur);
      final msg = form.c('field', {
        'var': 'message',
        'type': 'text-multi',
        'label': 'Outage description',
      });
      for (final line in _sosFields['message'] ?? const <String>[]) {
        msg.c('value').t(line);
      }
      final plan = form.c('field', {
        'var': 'plan',
        'type': 'text-multi',
        'label': 'Recovery plan',
      });
      for (final line in _sosFields['plan'] ?? const <String>[]) {
        plan.c('value').t(line);
      }
      return AdHocResult.executing(payload: form, defaultAction: 'complete');
    }
    final fields = _formFields(submit);
    for (final v in sosVars) {
      final vs = fields[v]?.where((s) => s.isNotEmpty).toList();
      if (vs == null || vs.isEmpty) {
        _sosFields.remove(v);
      } else {
        _sosFields[v] = vs;
      }
    }
    return AdHocResult.completed(
      noteType: 'info',
      noteText: _sosFields.values.any((v) => v.isNotEmpty)
          ? 'outage status set'
          : 'outage status cleared',
    );
  }

  /// XEP-0337 Event Logging: render [log] as a `<message type='headline'>`
  /// containing `<log xmlns='urn:xmpp:eventlog'/>` and deliver one copy
  /// to every admin bare JID that currently has at least one active
  /// session. Also emits the rendered stanza on the server's `'log'`
  /// event so out-of-band sinks (file, syslog, SIEM) can subscribe.
  /// Returns the number of admin sessions the message was delivered to.
  int logEvent(EventLog log) {
    Element build(String? to) {
      final attrs = <String, String>{
        'from': domain,
        'type': 'headline',
        if (to != null) 'to': to,
      };
      final msg = Element('message', attrs);
      msg.c('log', <String, String>{
        'xmlns': nsEventLog,
        'id': log.id,
        'timestamp': log.timestamp.toUtc().toIso8601String(),
        if (log.type != null) 'type': log.type!,
        if (log.level != null) 'level': log.level!,
        if (log.object != null) 'object': log.object!,
        if (log.subject != null) 'subject': log.subject!,
        if (log.facility != null) 'facility': log.facility!,
        if (log.module != null) 'module': log.module!,
      });
      for (final entry in log.tags.entries) {
        msg.c('tag', {'name': entry.key, 'value': entry.value});
      }
      if (log.message != null) {
        msg.c('body').t(log.message!);
      }
      return msg;
    }

    events.emit('log', build(null));
    var delivered = 0;
    for (final admin in admins) {
      final list = _sessions[admin];
      if (list == null || list.isEmpty) continue;
      _deliverToJid(parseJid(admin), build(admin));
      delivered += list.length;
    }
    return delivered;
  }

  /// XEP-0157 server-info form. Appended to the server's disco#info
  /// reply when any contact-address field is configured.
  void _appendServerInfoForm(Element query) {
    if (_contactAddresses.isEmpty) return;
    final hasAny = _contactAddresses.values.any((v) => v.isNotEmpty);
    if (!hasAny) return;
    final x = query.c('x', {'xmlns': nsXData, 'type': 'result'});
    final ft = x.c('field', {'var': 'FORM_TYPE', 'type': 'hidden'});
    ft.c('value').t(nsServerInfo);
    final ordered = _contactAddresses.keys.toList()..sort();
    for (final fieldVar in ordered) {
      final addrs = _contactAddresses[fieldVar] ?? const <String>[];
      if (addrs.isEmpty) continue;
      final f = x.c('field', {'var': fieldVar, 'type': 'list-multi'});
      for (final a in addrs) {
        f.c('value').t(a);
      }
    }
  }

  void _replyDiscoInfo(JID to, String id, {String? node, Element? original}) {
    // XEP-0115: if the query carries a node='${capsNode}#${ver}' attr,
    // only answer when it matches our current caps; echo node= back.
    // Any other node value is unknown -> item-not-found per XEP-0030.
    if (node != null && node != '${caps.node}#${caps.ver}') {
      if (original != null) {
        _replyIqError(to, id, 'item-not-found', 'cancel');
      }
      return;
    }
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final q = iq.c('query', {
      'xmlns': nsDiscoInfo,
      if (node != null) 'node': node,
    });
    q.c('identity', {
      'category': _identityCategory,
      'type': _identityType,
      'name': _identityName,
    });
    for (final f in discoFeatures) {
      q.c('feature', {'var': f});
    }
    _appendServerInfoForm(q);
    _appendSosForm(q);
    _deliverToJid(to, iq);
  }

  void _replyRoster(JID to, String id, [Element? query]) {
    final ownerBare = to.bare().toString();
    final currentVer = rosterStore.version(ownerBare);
    final clientVer = query?.attrs['ver'];
    // XEP-0237: if the client's version matches, return an empty
    // result iq; the client may rely on cached roster + any future
    // pushes.
    if (clientVer != null && clientVer == currentVer) {
      _replyEmptyResult(to, id);
      return;
    }
    final items = _effectiveRoster(ownerBare);
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final q = iq.c('query', {'xmlns': nsRoster, 'ver': currentVer});
    for (final it in items) {
      q.appendChild(it.toXml());
    }
    _deliverToJid(to, iq);
  }

  void _applyRosterSet(JID owner, String id, Element query) {
    final ownerBare = owner.bare().toString();
    final items = query.getChildren('item');
    for (final item in items) {
      final jidAttr = item.attrs['jid'];
      if (jidAttr == null || jidAttr.isEmpty) continue;
      final contact = parseJid(jidAttr).bare();
      if (item.attrs['subscription'] == 'remove') {
        if (rosterStore.remove(ownerBare, contact.toString())) {
          _pushRosterRemove(ownerBare, contact);
        }
        continue;
      }
      final existing = rosterStore.getItem(ownerBare, contact.toString());
      final ri = RosterItem(
        jid: contact,
        name: item.attrs['name'] ?? existing?.name,
        subscription: existing?.subscription ?? Subscription.none,
        groups: item.getChildren('group').map((g) => g.text),
      );
      rosterStore.put(ownerBare, ri);
      _pushRosterItem(ownerBare, ri);
    }
    _replyEmptyResult(owner, id);
  }

  void _pushRosterItem(String ownerBare, RosterItem item) {
    final sessions = _sessions[ownerBare];
    if (sessions == null) return;
    for (final s in sessions) {
      final full = s.boundJid;
      if (full == null) continue;
      final iq = Element('iq', {
        'type': 'set',
        'id': 'push-${DateTime.now().microsecondsSinceEpoch}',
        'to': full.toString(),
      });
      iq
          .c('query', {
            'xmlns': nsRoster,
            'ver': rosterStore.version(ownerBare),
          })
          .appendChild(item.toXml());
      unawaited(s.deliver(iq));
    }
  }

  void _pushRosterRemove(String ownerBare, JID contact) {
    final sessions = _sessions[ownerBare];
    if (sessions == null) return;
    for (final s in sessions) {
      final full = s.boundJid;
      if (full == null) continue;
      final iq = Element('iq', {
        'type': 'set',
        'id': 'push-${DateTime.now().microsecondsSinceEpoch}',
        'to': full.toString(),
      });
      iq
          .c('query', {
            'xmlns': nsRoster,
            'ver': rosterStore.version(ownerBare),
          })
          .c('item', {'jid': contact.toString(), 'subscription': 'remove'});
      unawaited(s.deliver(iq));
    }
  }

  void _replyIqError(JID to, String id, String condition, String type) {
    final iq = Element('iq', {
      'type': 'error',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final err = iq.c('error', {'type': type});
    err.c(condition, {'xmlns': nsStanzas});
    _deliverToJid(to, iq);
  }

  // -- vCard (XEP-0054) ----------------------------------------------------

  void _replyVCardSelf(JID to, String id) {
    final bare = to.bare().toString();
    final stored = vcardStore.get(bare);
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    iq.appendChild(_cloneOrEmptyVCard(stored));
    _deliverToJid(to, iq);
  }

  void _replyVCardGet(JID requester, Element iq, JID targetJid) {
    final id = iq.attrs['id'] ?? '';
    final stored = vcardStore.get(targetJid.bare().toString());
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': targetJid.bare().toString(),
      'to': requester.toString(),
    });
    reply.appendChild(_cloneOrEmptyVCard(stored));
    _deliverToJid(requester, reply);
  }

  // -- XEP-0163 Personal Eventing Protocol --------------------------------

  /// Dispatch a `<pubsub xmlns=nsPubsub>` iq addressed to the owner's
  /// bare JID. Supports publish, retract, items get.
  void _handlePep(JID from, Element iq, JID owner, Element pubsub) {
    final id = iq.attrs['id'] ?? '';
    final type = iq.attrs['type'];
    final ownerBare = owner.bare().toString();
    final fromBare = from.bare().toString();
    final isOwnerNs = pubsub.attrs['xmlns'] == nsPubsubOwner;

    if (isOwnerNs) {
      // pubsub#owner: delete, purge — owner-only.
      if (fromBare != ownerBare) {
        _replyIqError(from, id, 'forbidden', 'auth');
        return;
      }
      if (type != 'set' && type != 'get') {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      final delete = pubsub.getChild('delete');
      if (type == 'set' && delete != null) {
        final node = delete.attrs['node'];
        if (node == null || node.isEmpty) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
        pepStore.deleteNode(ownerBare: ownerBare, node: node);
        _replyEmptyResult(from, id);
        _broadcastPepNodeDeleted(owner, node);
        return;
      }
      final purge = pubsub.getChild('purge');
      if (type == 'set' && purge != null) {
        final node = purge.attrs['node'];
        if (node == null || node.isEmpty) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
        pepStore.purge(ownerBare: ownerBare, node: node);
        _replyEmptyResult(from, id);
        return;
      }
      if (type == 'get' && pubsub.getChild('affiliations') != null) {
        final reply = Element('iq', {
          'type': 'result',
          'id': id,
          'from': ownerBare,
          'to': from.toString(),
        });
        final out = reply.c('pubsub', {'xmlns': nsPubsubOwner})
          ..c('affiliations');
        for (final node in pepStore.nodes(ownerBare)) {
          out.children.whereType<Element>().first.c('affiliation', {
            'jid': ownerBare,
            'affiliation': 'owner',
            'node': node,
          });
        }
        _deliverToJid(from, reply);
        return;
      }
      _replyIqError(from, id, 'feature-not-implemented', 'cancel');
      return;
    }

    final publish = pubsub.getChild('publish');
    if (type == 'set' && publish != null) {
      if (fromBare != ownerBare) {
        _replyIqError(from, id, 'forbidden', 'auth');
        return;
      }
      final node = publish.attrs['node'];
      if (node == null || node.isEmpty) {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      final itemEl = publish.getChild('item');
      if (itemEl == null) {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      final payload = itemEl.children.whereType<Element>().firstOrNull;
      if (payload == null) {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      final itemId = (itemEl.attrs['id']?.isNotEmpty ?? false)
          ? itemEl.attrs['id']!
          : 'pep-${++_sidCounter}-${DateTime.now().microsecondsSinceEpoch}';
      // XEP-0402 §4.3: bookmarks:1 node accepts only <conference
      // xmlns='urn:xmpp:bookmarks:1'/> items whose id is a JID.
      if (node == nsBookmarks2) {
        if (payload.name != 'conference' ||
            payload.attrs['xmlns'] != nsBookmarks2) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
        if (!_isValidJid(itemId)) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
      }
      // XEP-0490 §4: mds:displayed:0 node accepts only <displayed
      // xmlns='urn:xmpp:mds:displayed:0'><stanza-id .../></displayed>
      // items whose id is the conversation's bare JID.
      if (node == nsMdsDisplayed) {
        if (payload.name != 'displayed' ||
            payload.attrs['xmlns'] != nsMdsDisplayed) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
        final sid = payload.getChild('stanza-id', nsSid);
        if (sid == null ||
            (sid.attrs['id']?.isEmpty ?? true) ||
            (sid.attrs['by']?.isEmpty ?? true)) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
        if (!_isValidJid(itemId)) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
      }
      // XEP-0107/0108/0118/0080 PEP payload nodes: the published item's
      // child element MUST be `<mood|activity|tune|geoloc xmlns=node>`.
      // An empty payload element is allowed (XEP-0163 §5.5: clearing
      // the published state for that PEP topic).
      const _pepPayloadNames = <String, String>{
        nsUserMood: 'mood',
        nsUserActivity: 'activity',
        nsUserTune: 'tune',
        nsUserLocation: 'geoloc',
        nsNotificationSettings: 'settings',
      };
      final expectedName = _pepPayloadNames[node];
      if (expectedName != null) {
        if (payload.name != expectedName || payload.attrs['xmlns'] != node) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
      }
      pepStore.publish(
        ownerBare: ownerBare,
        node: node,
        itemId: itemId,
        payload: _cloneElement(payload),
      );
      // XEP-0398: mirror PEP avatar publishes into the user's vCard
      // PHOTO so legacy XEP-0153/0054 clients see the same picture.
      if (node == nsAvatarData || node == nsAvatarMetadata) {
        _syncAvatarFromPep(ownerBare);
      }
      // iq result echoes the published item id.
      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': ownerBare,
        'to': from.toString(),
      });
      reply.c('pubsub', {'xmlns': nsPubsub}).c('publish', {'node': node}).c(
        'item',
        {'id': itemId},
      );
      _deliverToJid(from, reply);
      _broadcastPepEvent(owner, node, itemId, payload);
      return;
    }

    final retract = pubsub.getChild('retract');
    if (type == 'set' && retract != null) {
      if (fromBare != ownerBare) {
        _replyIqError(from, id, 'forbidden', 'auth');
        return;
      }
      final node = retract.attrs['node'];
      final itemEl = retract.getChild('item');
      final itemId = itemEl?.attrs['id'];
      if (node == null || itemId == null) {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      pepStore.retract(ownerBare: ownerBare, node: node, itemId: itemId);
      _replyEmptyResult(from, id);
      return;
    }

    final itemsQ = pubsub.getChild('items');
    if (type == 'get' && itemsQ != null) {
      if (!_canSeePep(ownerBare: ownerBare, requesterBare: fromBare)) {
        _replyIqError(from, id, 'forbidden', 'auth');
        return;
      }
      final node = itemsQ.attrs['node'];
      if (node == null || node.isEmpty) {
        _replyIqError(from, id, 'bad-request', 'modify');
        return;
      }
      final maxStr = itemsQ.attrs['max_items'];
      final max = maxStr == null ? null : int.tryParse(maxStr);
      final items = pepStore.items(ownerBare: ownerBare, node: node, max: max);
      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': ownerBare,
        'to': from.toString(),
      });
      final out = reply.c('pubsub', {'xmlns': nsPubsub}).c('items', {
        'node': node,
      });
      for (final it in items) {
        final ie = out.c('item', {'id': it.id});
        ie.appendChild(_cloneElement(it.payload));
      }
      _deliverToJid(from, reply);
      return;
    }

    // XEP-0060 §5.6 / §5.7: requesting our own subscriptions or
    // affiliations. For a minimal PEP service we report no
    // subscriptions and `owner` affiliation for every node the
    // requester actually owns.
    if (type == 'get' && pubsub.getChild('subscriptions') != null) {
      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': ownerBare,
        'to': from.toString(),
      });
      reply.c('pubsub', {'xmlns': nsPubsub}).c('subscriptions');
      _deliverToJid(from, reply);
      return;
    }
    if (type == 'get' && pubsub.getChild('affiliations') != null) {
      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': ownerBare,
        'to': from.toString(),
      });
      final affs = reply.c('pubsub', {'xmlns': nsPubsub}).c('affiliations');
      if (fromBare == ownerBare) {
        for (final node in pepStore.nodes(ownerBare)) {
          affs.c('affiliation', {'node': node, 'affiliation': 'owner'});
        }
      }
      _deliverToJid(from, reply);
      return;
    }

    _replyIqError(from, id, 'feature-not-implemented', 'cancel');
  }

  bool _canSeePep({required String ownerBare, required String requesterBare}) {
    if (ownerBare == requesterBare) return true;
    for (final it in _effectiveRoster(ownerBare)) {
      if (it.jid.bare().toString() == requesterBare) {
        return it.subscription == Subscription.from ||
            it.subscription == Subscription.both;
      }
    }
    return false;
  }

  void _replyPepDiscoInfo(JID requester, Element iq, JID owner, String node) {
    final id = iq.attrs['id'] ?? '';
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': owner.bare().toString(),
      'to': requester.toString(),
    });
    final q = reply.c('query', {'xmlns': nsDiscoInfo, 'node': node});
    q.c('identity', {'category': 'pubsub', 'type': 'leaf'});
    q.c('feature', {'var': nsPubsub});
    q.c('feature', {'var': '$nsPubsub#publish'});
    q.c('feature', {'var': '$nsPubsub#persistent-items'});
    _deliverToJid(requester, reply);
  }

  void _replyPepDiscoItems(JID requester, Element iq, JID owner) {
    final id = iq.attrs['id'] ?? '';
    final ownerBare = owner.bare().toString();
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': ownerBare,
      'to': requester.toString(),
    });
    final q = reply.c('query', {'xmlns': nsDiscoItems});
    if (_canSeePep(
      ownerBare: ownerBare,
      requesterBare: requester.bare().toString(),
    )) {
      for (final node in pepStore.nodes(ownerBare)) {
        q.c('item', {'jid': ownerBare, 'node': node});
      }
    }
    _deliverToJid(requester, reply);
  }

  void _broadcastPepNodeDeleted(JID owner, String node) {
    final ownerBare = owner.bare().toString();
    final recipients = <String>{ownerBare};
    for (final it in _effectiveRoster(ownerBare)) {
      if (it.subscription == Subscription.from ||
          it.subscription == Subscription.both) {
        recipients.add(it.jid.bare().toString());
      }
    }
    for (final recipBare in recipients) {
      final list = _sessions[recipBare];
      final remote = clusterRouter;
      final hasRemote =
          remote != null && remote.hasRemoteBinding(recipBare);
      if ((list == null || list.isEmpty) && !hasRemote) continue;
      final msg = Element('message', {
        'from': ownerBare,
        'to': recipBare,
        'type': 'headline',
      });
      msg.c('event', {'xmlns': nsPubsubEvent}).c('delete', {'node': node});
      _deliverToJid(parseJid(recipBare), msg);
    }
  }

  /// XEP-0163 §3: when a contact comes online, deliver them the last
  /// item of every PEP node we own. Called from `_handleSelfPresence`
  /// after broadcasting first-available presence to subscribers.
  void _replayPepToSubscribers(JID owner) {
    final ownerBare = owner.bare().toString();
    final nodes = pepStore.nodes(ownerBare);
    if (nodes.isEmpty) return;
    final recipients = <String>{};
    for (final it in _effectiveRoster(ownerBare)) {
      if (it.subscription == Subscription.from ||
          it.subscription == Subscription.both) {
        recipients.add(it.jid.bare().toString());
      }
    }
    for (final node in nodes) {
      final items = pepStore.items(ownerBare: ownerBare, node: node, max: 1);
      if (items.isEmpty) continue;
      final last = items.last;
      for (final recipBare in recipients) {
        final list = _sessions[recipBare];
        final remote = clusterRouter;
        final hasRemote =
            remote != null && remote.hasRemoteBinding(recipBare);
        if ((list == null || list.isEmpty) && !hasRemote) continue;
        final msg = Element('message', {
          'from': ownerBare,
          'to': recipBare,
          'type': 'headline',
        });
        final event = msg.c('event', {'xmlns': nsPubsubEvent});
        final outItems = event.c('items', {'node': node});
        final ie = outItems.c('item', {'id': last.id});
        ie.appendChild(_cloneElement(last.payload));
        _deliverToJid(parseJid(recipBare), msg);
      }
    }
  }

  void _broadcastPepEvent(
    JID owner,
    String node,
    String itemId,
    Element payload,
  ) {
    final ownerBare = owner.bare().toString();
    final recipients = <String>{ownerBare};
    for (final it in _effectiveRoster(ownerBare)) {
      if (it.subscription == Subscription.from ||
          it.subscription == Subscription.both) {
        recipients.add(it.jid.bare().toString());
      }
    }
    for (final recipBare in recipients) {
      final list = _sessions[recipBare];
      final remote = clusterRouter;
      final hasRemote =
          remote != null && remote.hasRemoteBinding(recipBare);
      if ((list == null || list.isEmpty) && !hasRemote) continue;
      final msg = Element('message', {
        'from': ownerBare,
        'to': recipBare,
        'type': 'headline',
      });
      final event = msg.c('event', {'xmlns': nsPubsubEvent});
      final items = event.c('items', {'node': node});
      final ie = items.c('item', {'id': itemId});
      ie.appendChild(_cloneElement(payload));
      _deliverToJid(parseJid(recipBare), msg);
    }
  }

  void _applyVCardSet(JID from, String id, Element vcard) {
    final bare = from.bare().toString();
    vcardStore.put(bare, _cloneElement(vcard));
    _replyEmptyResult(from, id);
    // XEP-0398: mirror vCard PHOTO into the user's PEP avatar nodes so
    // modern XEP-0084 clients see the same picture.
    _syncAvatarFromVCard(from, bare);
  }

  Element _cloneOrEmptyVCard(Element? stored) {
    if (stored != null) return _cloneElement(stored);
    return Element('vCard', {'xmlns': nsVCard});
  }

  /// XEP-0153 §4.2: advisory hash of the user's PHOTO/BINVAL (sha1 hex),
  /// or null when no vCard or no photo binary is stored.
  String? _vcardPhotoHash(String bareJid) {
    final vc = vcardStore.get(bareJid);
    if (vc == null) return null;
    final photo = vc.getChild('PHOTO');
    if (photo == null) return null;
    final binval = photo.getChild('BINVAL');
    if (binval == null) return null;
    final b64 = binval.text.replaceAll(RegExp(r'\s+'), '');
    if (b64.isEmpty) return null;
    final List<int> bytes;
    try {
      bytes = base64.decode(b64);
    } on FormatException {
      return null;
    }
    return sha1.convert(bytes).toString();
  }

  /// XEP-0153 §4.1: stamp `<x xmlns='vcard-temp:x:update'><photo>HASH</photo></x>`
  /// (empty `<photo/>` if no photo) on outgoing available presence.
  /// Preserves any update element the client already added.
  void _stampVCardPhoto(Element presence, String bareJid) {
    if (presence.getChild('x', nsVCardUpdate) != null) return;
    final x = Element('x', {'xmlns': nsVCardUpdate});
    final hash = _vcardPhotoHash(bareJid);
    if (hash != null) {
      x.c('photo').t(hash);
    } else {
      x.c('photo');
    }
    presence.appendChild(x);
  }

  // -- XEP-0398 PEP/vCard avatar bridging --

  /// Copy the user's vCard `<PHOTO/>` into the PEP `urn:xmpp:avatar:data`
  /// and `urn:xmpp:avatar:metadata` nodes. No-op if the vCard has no
  /// inline photo binary.
  void _syncAvatarFromVCard(JID owner, String bareJid) {
    final vc = vcardStore.get(bareJid);
    if (vc == null) return;
    final photo = vc.getChild('PHOTO');
    if (photo == null) return;
    final binval = photo.getChild('BINVAL');
    final type = photo.getChildText('TYPE') ?? 'image/png';
    if (binval == null) return;
    final b64 = binval.text.replaceAll(RegExp(r'\s+'), '');
    if (b64.isEmpty) return;
    final List<int> bytes;
    try {
      bytes = base64.decode(b64);
    } on FormatException {
      return;
    }
    final hash = sha1.convert(bytes).toString();
    // Skip if PEP already has this hash (avoid feedback loop with
    // _syncAvatarFromPep when both publish to the other).
    final existing = pepStore.items(
      ownerBare: bareJid,
      node: nsAvatarData,
      max: 1,
    );
    if (existing.isNotEmpty && existing.last.id == hash) return;

    final dataEl = Element('data', {'xmlns': nsAvatarData})..t(b64);
    pepStore.publish(
      ownerBare: bareJid,
      node: nsAvatarData,
      itemId: hash,
      payload: dataEl,
    );
    _broadcastPepEvent(owner, nsAvatarData, hash, dataEl);

    final metaEl = Element('metadata', {'xmlns': nsAvatarMetadata});
    metaEl.c('info', {
      'id': hash,
      'bytes': bytes.length.toString(),
      'type': type,
    });
    pepStore.publish(
      ownerBare: bareJid,
      node: nsAvatarMetadata,
      itemId: hash,
      payload: metaEl,
    );
    _broadcastPepEvent(owner, nsAvatarMetadata, hash, metaEl);
  }

  /// Copy the user's latest PEP avatar into their vCard `<PHOTO/>` so
  /// legacy XEP-0153 clients see the same image. Requires both the
  /// `urn:xmpp:avatar:data` item (binary) and the matching
  /// `urn:xmpp:avatar:metadata` `<info type>` (mime type).
  void _syncAvatarFromPep(String bareJid) {
    final dataItems = pepStore.items(
      ownerBare: bareJid,
      node: nsAvatarData,
      max: 1,
    );
    if (dataItems.isEmpty) return;
    final dataItem = dataItems.last;
    if (dataItem.payload.name != 'data') return;
    final b64 = dataItem.payload.text.replaceAll(RegExp(r'\s+'), '');
    if (b64.isEmpty) return;

    String type = 'image/png';
    final metaItems = pepStore.items(
      ownerBare: bareJid,
      node: nsAvatarMetadata,
      max: 8,
    );
    for (final m in metaItems) {
      if (m.id != dataItem.id) continue;
      final info = m.payload.getChild('info');
      final t = info?.attrs['type'];
      if (t != null && t.isNotEmpty) {
        type = t;
        break;
      }
    }

    final existing =
        vcardStore.get(bareJid) ?? Element('vCard', {'xmlns': nsVCard});
    final vc = _cloneElement(existing);
    // Skip if vCard already carries the same binary (avoid feedback
    // loop with _syncAvatarFromVCard).
    final curBinval = vc.getChild('PHOTO')?.getChildText('BINVAL');
    if (curBinval != null && curBinval.replaceAll(RegExp(r'\s+'), '') == b64) {
      return;
    }
    vc.children.removeWhere((e) => e is Element && e.name == 'PHOTO');
    final photo = vc.c('PHOTO');
    photo.c('TYPE').t(type);
    photo.c('BINVAL').t(b64);
    vcardStore.put(bareJid, vc);
  }

  // -- last activity (XEP-0012) -------------------------------------------

  void _replyLastServer(JID to, String id) {
    final seconds = DateTime.now().difference(_startedAt).inSeconds;
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    iq.c('query', {'xmlns': nsLast, 'seconds': '$seconds'});
    _deliverToJid(to, iq);
  }

  void _replyLastUser(JID requester, Element iq, JID targetJid) {
    final id = iq.attrs['id'] ?? '';
    final bare = targetJid.bare().toString();
    final online = _sessions.containsKey(bare);
    final seconds = online
        ? 0
        : (_lastLogout[bare] == null
              ? 0
              : DateTime.now().difference(_lastLogout[bare]!).inSeconds);
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': bare,
      'to': requester.toString(),
    });
    reply.c('query', {'xmlns': nsLast, 'seconds': '$seconds'});
    _deliverToJid(requester, reply);
  }

  // -- disco#items (XEP-0030) ---------------------------------------------

  void _replyDiscoItems(JID to, String id, [String? node]) {
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final q = iq.c('query', {
      'xmlns': nsDiscoItems,
      if (node != null) 'node': node,
    });
    if (node == nsCommands) {
      final names = _adHocCommands.keys.toList()..sort();
      for (final n in names) {
        final c = _adHocCommands[n]!;
        if (c.adminOnly && !admins.contains(to.bare().toString())) continue;
        q.c('item', {'jid': domain, 'node': c.node, 'name': c.name});
      }
    } else if (node == null) {
      final muc = mucService;
      if (muc != null) {
        q.c('item', {'jid': muc.host, 'name': 'Chatrooms'});
      }
      final proxy = socks5Proxy;
      if (proxy != null) {
        q.c('item', {'jid': proxy.host, 'name': 'SOCKS5 Bytestreams'});
      }
      for (final c in _components.values) {
        q.c('item', {'jid': c.host});
      }
    }
    _deliverToJid(to, iq);
  }

  /// XEP-0133 built-in admin commands. Each is `adminOnly: true` so
  /// dispatch returns `<forbidden/>` for non-admin requesters and the
  /// disco#items listing on `node='http://jabber.org/protocol/commands'`
  /// hides them from non-admins. Currently implements:
  ///   - `#get-online-users-num` (XEP-0133 §4.1)
  ///   - `#get-online-users-list` (XEP-0133 §4.2)
  ///   - `#get-registered-users-num` (XEP-0133 §4.5)
  List<AdHocCommand> _builtinAdminCommands() => [
    AdHocCommand(
      node: '$nsAdmin#get-online-users-num',
      name: 'Get Number of Online Users',
      adminOnly: true,
      execute: (_, __) {
        final n = _sessions.length;
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        x
            .c('field', {
              'var': 'onlineuserstotal',
              'label': 'Number of online users',
            })
            .c('value')
            .t('$n');
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-online-users-list',
      name: 'Get List of Online Users',
      adminOnly: true,
      execute: (_, __) {
        final jids = _sessions.keys.toList()..sort();
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        final field = x.c('field', {
          'var': 'onlineuserjids',
          'label': 'The list of online users',
          'type': 'jid-multi',
        });
        for (final j in jids) {
          field.c('value').t(j);
        }
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-registered-users-num',
      name: 'Get Number of Registered Users',
      adminOnly: true,
      execute: (_, __) {
        final n = userStore.listUsers().length;
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        x
            .c('field', {
              'var': 'registereduserstotal',
              'label': 'Number of registered users',
            })
            .c('value')
            .t('$n');
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#add-user',
      name: 'Add User',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Adding a User');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjid',
                'type': 'jid-single',
                'label': 'The account to be created',
              })
              .c('required');
          form
              .c('field', {
                'var': 'password',
                'type': 'text-private',
                'label': 'The password for this account',
              })
              .c('required');
          form.c('field', {
            'var': 'password-verify',
            'type': 'text-private',
            'label': 'Retype password',
          });
          form.c('field', {
            'var': 'email',
            'type': 'text-single',
            'label': 'Email address',
          });
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final fields = _formFields(submit);
        final jidStr = fields['accountjid']?.firstOrNull ?? '';
        final pass = fields['password']?.firstOrNull ?? '';
        final verify = fields['password-verify']?.firstOrNull;
        if (jidStr.isEmpty || pass.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid and password are required',
          );
        }
        if (verify != null && verify.isNotEmpty && verify != pass) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'passwords do not match',
          );
        }
        final JID newJid;
        try {
          newJid = parseJid(jidStr);
        } catch (_) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'invalid accountjid',
          );
        }
        if (newJid.domain != domain) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid must be on $domain',
          );
        }
        if (!userStore.register(newJid.local, pass)) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'account already exists',
          );
        }
        return AdHocResult.completed(
          noteType: 'info',
          noteText: 'created ${newJid.bare()}',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#delete-user',
      name: 'Delete User',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Deleting a User');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjids',
                'type': 'jid-multi',
                'label': 'The accounts to be deleted',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jids = _formFields(submit)['accountjids'] ?? const <String>[];
        if (jids.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'no accountjids supplied',
          );
        }
        final removed = <String>[];
        final skipped = <String>[];
        for (final j in jids) {
          try {
            final pj = parseJid(j);
            if (pj.domain != domain) {
              skipped.add(j);
              continue;
            }
            _endSessionsFor(pj.bare(), 'system-shutdown');
            if (userStore.deleteUser(pj.local)) {
              removed.add(pj.bare().toString());
            } else {
              skipped.add(j);
            }
          } catch (_) {
            skipped.add(j);
          }
        }
        return AdHocResult.completed(
          noteType: skipped.isEmpty ? 'info' : 'warn',
          noteText: 'deleted ${removed.length}; skipped ${skipped.length}',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#end-user-session',
      name: 'End User Session',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Ending a User Session');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjids',
                'type': 'jid-multi',
                'label': 'The accounts whose sessions will end',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jids = _formFields(submit)['accountjids'] ?? const <String>[];
        if (jids.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'no accountjids supplied',
          );
        }
        var killed = 0;
        for (final j in jids) {
          try {
            final pj = parseJid(j);
            if (pj.domain != domain) continue;
            killed += _endSessionsFor(pj.bare(), 'policy-violation');
          } catch (_) {}
        }
        return AdHocResult.completed(
          noteType: 'info',
          noteText: 'ended $killed session(s)',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#announce',
      name: 'Send Announcement to Online Users',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Sending Announcement to Online Users');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form.c('field', {
            'var': 'subject',
            'type': 'text-single',
            'label': 'Subject',
          });
          form
              .c('field', {
                'var': 'body',
                'type': 'text-multi',
                'label': 'Announcement',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final fields = _formFields(submit);
        final body = (fields['body'] ?? const <String>[]).join('\n');
        final subject = fields['subject']?.firstOrNull;
        if (body.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'announcement body is empty',
          );
        }
        var delivered = 0;
        for (final entry in _sessions.entries) {
          for (final s in List<ServerStream>.from(entry.value)) {
            final to = s.boundJid;
            if (to == null) continue;
            final msg = Element('message', {
              'type': 'headline',
              'from': domain,
              'to': to.toString(),
            });
            if (subject != null && subject.isNotEmpty) {
              msg.c('subject').t(subject);
            }
            msg.c('body').t(body);
            _deliverToJid(to, msg);
            delivered++;
          }
        }
        return AdHocResult.completed(
          noteType: 'info',
          noteText: 'announcement delivered to $delivered session(s)',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#set-motd',
      name: 'Set Message of the Day',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _motdSetOrEdit(cmd, prefill: false),
    ),
    AdHocCommand(
      node: '$nsAdmin#edit-motd',
      name: 'Edit Message of the Day',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _motdSetOrEdit(cmd, prefill: true),
    ),
    AdHocCommand(
      node: '$nsAdmin#delete-motd',
      name: 'Delete Message of the Day',
      adminOnly: true,
      execute: (_, __) {
        _motdSubject = null;
        _motdBody = null;
        return null;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#set-welcome',
      name: 'Set Welcome Message',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) => _welcomeSet(cmd),
    ),
    AdHocCommand(
      node: '$nsAdmin#delete-welcome',
      name: 'Delete Welcome Message',
      adminOnly: true,
      execute: (_, __) {
        _welcomeSubject = null;
        _welcomeBody = null;
        // Re-arm: if a new welcome is set later, prior recipients
        // should receive it the next time they bind.
        _welcomed.clear();
        return null;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#edit-blacklist',
      name: 'Edit Blacklist',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _editBlockList(cmd, whitelist: false),
    ),
    AdHocCommand(
      node: '$nsAdmin#edit-whitelist',
      name: 'Edit Whitelist',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _editBlockList(cmd, whitelist: true),
    ),
    AdHocCommand(
      node: '$nsAdmin#shutdown',
      name: 'Shut Down Service',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _shutdownOrRestart(cmd, restart: false),
    ),
    AdHocCommand(
      node: '$nsAdmin#restart',
      name: 'Restart Service',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) =>
          _shutdownOrRestart(cmd, restart: true),
    ),
    AdHocCommand(
      node: '$nsSos#set',
      name: 'Set Service Outage Status',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) => _sosSet(cmd),
    ),
    AdHocCommand(
      node: '$nsSos#clear',
      name: 'Clear Service Outage Status',
      adminOnly: true,
      execute: (_, __) {
        _sosFields.clear();
        return null;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#change-user-password',
      name: 'Change User Password',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Changing a User Password');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjid',
                'type': 'jid-single',
                'label': 'The account for which the password will be changed',
              })
              .c('required');
          form
              .c('field', {
                'var': 'password',
                'type': 'text-private',
                'label': 'The new password for this account',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final fields = _formFields(submit);
        final jidStr = fields['accountjid']?.firstOrNull ?? '';
        final pass = fields['password']?.firstOrNull ?? '';
        if (jidStr.isEmpty || pass.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid and password are required',
          );
        }
        final JID pj;
        try {
          pj = parseJid(jidStr);
        } catch (_) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'invalid accountjid',
          );
        }
        if (pj.domain != domain) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid must be on $domain',
          );
        }
        if (!userStore.setPassword(pj.local, pass)) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'no such account or store is read-only',
          );
        }
        return AdHocResult.completed(
          noteType: 'info',
          noteText: 'password changed for ${pj.bare()}',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-user-roster',
      name: "Get User's Roster",
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t("Getting a User's Roster");
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjid',
                'type': 'jid-single',
                'label': 'The account whose roster will be retrieved',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jidStr = _formFields(submit)['accountjid']?.firstOrNull ?? '';
        if (jidStr.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid is required',
          );
        }
        final JID pj;
        try {
          pj = parseJid(jidStr);
        } catch (_) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'invalid accountjid',
          );
        }
        if (pj.domain != domain) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid must be on $domain',
          );
        }
        final items = rosterStore.get(pj.bare().toString());
        final q = Element('query', {'xmlns': nsRoster});
        for (final it in items) {
          q.appendChild(it.toXml());
        }
        return AdHocResult.completed(payload: q);
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-user-lastlogin',
      name: "Get User's Last Login Time",
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t("Getting User's Last Login Time");
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjid',
                'type': 'jid-single',
                'label':
                    'The account for which the last login time will be retrieved',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jidStr = _formFields(submit)['accountjid']?.firstOrNull ?? '';
        if (jidStr.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid is required',
          );
        }
        final JID pj;
        try {
          pj = parseJid(jidStr);
        } catch (_) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'invalid accountjid',
          );
        }
        if (pj.domain != domain) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'accountjid must be on $domain',
          );
        }
        final bare = pj.bare().toString();
        final online = _sessions[bare]?.isNotEmpty ?? false;
        final last = _lastLogout[bare];
        final value = online
            ? 'online'
            : (last?.toUtc().toIso8601String() ?? 'never');
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        x
            .c('field', {
              'var': 'lastlogin',
              'label': 'Last login (or "online" / "never")',
            })
            .c('value')
            .t(value);
        return AdHocResult.completed(payload: x);
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-registered-users-list',
      name: 'Get List of Registered Users',
      adminOnly: true,
      execute: (_, __) {
        final users = userStore.listUsers().toList()..sort();
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        final field = x.c('field', {
          'var': 'registereduserjids',
          'label': 'The list of registered users',
          'type': 'jid-multi',
        });
        for (final u in users) {
          field.c('value').t('$u@$domain');
        }
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-active-users-num',
      name: 'Get Number of Active Users',
      adminOnly: true,
      execute: (_, __) {
        final n = _sessions.length;
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        x
            .c('field', {
              'var': 'activeuserstotal',
              'label': 'Number of active users',
            })
            .c('value')
            .t('$n');
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-active-users-list',
      name: 'Get List of Active Users',
      adminOnly: true,
      execute: (_, __) {
        final jids = _sessions.keys.toList()..sort();
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        final field = x.c('field', {
          'var': 'activeuserjids',
          'label': 'The list of active users',
          'type': 'jid-multi',
        });
        for (final j in jids) {
          field.c('value').t(j);
        }
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#disable-user',
      name: 'Disable a User',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Disabling a User');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjids',
                'type': 'jid-multi',
                'label': 'The accounts to be disabled',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jids = _formFields(submit)['accountjids'] ?? const <String>[];
        if (jids.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'no accountjids supplied',
          );
        }
        final disabled = <String>[];
        final skipped = <String>[];
        for (final j in jids) {
          try {
            final pj = parseJid(j);
            if (pj.domain != domain) {
              skipped.add(j);
              continue;
            }
            if (userStore.disableUser(pj.local)) {
              _endSessionsFor(pj.bare(), 'policy-violation');
              disabled.add(pj.bare().toString());
            } else {
              skipped.add(j);
            }
          } catch (_) {
            skipped.add(j);
          }
        }
        return AdHocResult.completed(
          noteType: skipped.isEmpty ? 'info' : 'warn',
          noteText: 'disabled ${disabled.length}; skipped ${skipped.length}',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#reenable-user',
      name: 'Re-Enable a User',
      adminOnly: true,
      executeStaged: (from, cmd, action, sid) {
        final submit = cmd.getChild('x', nsXData);
        if (submit == null || submit.attrs['type'] != 'submit') {
          final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
          form.c('title').t('Re-Enabling a User');
          form
              .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
              .c('value')
              .t(nsAdmin);
          form
              .c('field', {
                'var': 'accountjids',
                'type': 'jid-multi',
                'label': 'The accounts to be re-enabled',
              })
              .c('required');
          return AdHocResult.executing(
            payload: form,
            defaultAction: 'complete',
          );
        }
        final jids = _formFields(submit)['accountjids'] ?? const <String>[];
        if (jids.isEmpty) {
          return AdHocResult.completed(
            noteType: 'error',
            noteText: 'no accountjids supplied',
          );
        }
        final reenabled = <String>[];
        final skipped = <String>[];
        for (final j in jids) {
          try {
            final pj = parseJid(j);
            if (pj.domain != domain) {
              skipped.add(j);
              continue;
            }
            if (userStore.reenableUser(pj.local)) {
              reenabled.add(pj.bare().toString());
            } else {
              skipped.add(j);
            }
          } catch (_) {
            skipped.add(j);
          }
        }
        return AdHocResult.completed(
          noteType: skipped.isEmpty ? 'info' : 'warn',
          noteText: 're-enabled ${reenabled.length}; skipped ${skipped.length}',
        );
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-disabled-users-num',
      name: 'Get Number of Disabled Users',
      adminOnly: true,
      execute: (_, __) {
        final n = userStore.listDisabledUsers().length;
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        x
            .c('field', {
              'var': 'disableduserstotal',
              'label': 'Number of disabled users',
            })
            .c('value')
            .t('$n');
        return x;
      },
    ),
    AdHocCommand(
      node: '$nsAdmin#get-disabled-users-list',
      name: 'Get List of Disabled Users',
      adminOnly: true,
      execute: (_, __) {
        final users = userStore.listDisabledUsers().toList()..sort();
        final x = Element('x', {'xmlns': nsXData, 'type': 'result'});
        x
            .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
            .c('value')
            .t(nsAdmin);
        final field = x.c('field', {
          'var': 'disableduserjids',
          'label': 'The list of disabled users',
          'type': 'jid-multi',
        });
        for (final u in users) {
          field.c('value').t('$u@$domain');
        }
        return x;
      },
    ),
  ];

  /// Shared form-render / form-process for #set-motd and #edit-motd.
  /// When [prefill] is true, the rendered form is populated with the
  /// currently stored MOTD subject/body (XEP-0133 §3.6.2 edit behaviour).
  AdHocResult _motdSetOrEdit(Element cmd, {required bool prefill}) {
    final submit = cmd.getChild('x', nsXData);
    if (submit == null || submit.attrs['type'] != 'submit') {
      final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
      form
          .c('title')
          .t(
            prefill
                ? 'Editing the Message of the Day'
                : 'Setting the Message of the Day',
          );
      form
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      final subjField = form.c('field', {
        'var': 'subject',
        'type': 'text-single',
        'label': 'Subject',
      });
      if (prefill && _motdSubject != null && _motdSubject!.isNotEmpty) {
        subjField.c('value').t(_motdSubject!);
      }
      final bodyField = form.c('field', {
        'var': 'body',
        'type': 'text-multi',
        'label': 'Message of the Day',
      });
      bodyField.c('required');
      if (prefill && _motdBody != null) {
        for (final line in _motdBody!.split('\n')) {
          bodyField.c('value').t(line);
        }
      }
      return AdHocResult.executing(payload: form, defaultAction: 'complete');
    }
    final fields = _formFields(submit);
    final body = (fields['body'] ?? const <String>[]).join('\n');
    final subject = fields['subject']?.firstOrNull;
    if (body.isEmpty) {
      return AdHocResult.completed(
        noteType: 'error',
        noteText: 'MOTD body is empty',
      );
    }
    _motdSubject = subject;
    _motdBody = body;
    return AdHocResult.completed(
      noteType: 'info',
      noteText: prefill ? 'MOTD updated' : 'MOTD set',
    );
  }

  /// XEP-0133 §4.5 #set-welcome form-render / submit-process.
  AdHocResult _welcomeSet(Element cmd) {
    final submit = cmd.getChild('x', nsXData);
    if (submit == null || submit.attrs['type'] != 'submit') {
      final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
      form.c('title').t('Setting the Welcome Message');
      form
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      form.c('field', {
        'var': 'subject',
        'type': 'text-single',
        'label': 'Subject',
      });
      form
          .c('field', {
            'var': 'body',
            'type': 'text-multi',
            'label': 'Welcome Message',
          })
          .c('required');
      return AdHocResult.executing(payload: form, defaultAction: 'complete');
    }
    final fields = _formFields(submit);
    final body = (fields['body'] ?? const <String>[]).join('\n');
    final subject = fields['subject']?.firstOrNull;
    if (body.isEmpty) {
      return AdHocResult.completed(
        noteType: 'error',
        noteText: 'welcome body is empty',
      );
    }
    _welcomeSubject = subject;
    _welcomeBody = body;
    // A new welcome message should reach all users on next bind.
    _welcomed.clear();
    return AdHocResult.completed(
      noteType: 'info',
      noteText: 'welcome message set',
    );
  }

  /// XEP-0133 §3.1 / §3.2 shared form-render and submit-handler for
  /// #shutdown and #restart. The 'delay' field is a list-single of
  /// seconds (per the spec's example values) and 'announcement' is an
  /// optional headline broadcast before the shutdown fires. If [restart]
  /// is true, the server emits 'restart' before closing so an embedder
  /// can relaunch.
  AdHocResult _shutdownOrRestart(Element cmd, {required bool restart}) {
    final submit = cmd.getChild('x', nsXData);
    if (submit == null || submit.attrs['type'] != 'submit') {
      final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
      form
          .c('title')
          .t(restart ? 'Restarting the Service' : 'Shutting Down the Service');
      form
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      final delay = form.c('field', {
        'var': 'delay',
        'type': 'list-single',
        'label': 'Time delay before the action, in seconds',
      });
      delay.c('value').t('0');
      for (final s in const [
        '0',
        '30',
        '60',
        '90',
        '120',
        '180',
        '240',
        '300',
        '600',
        '900',
        '1800',
        '3600',
      ]) {
        delay.c('option', {'label': '${s}s'}).c('value').t(s);
      }
      form.c('field', {
        'var': 'announcement',
        'type': 'text-multi',
        'label': 'Announcement (broadcast to all online users)',
      });
      return AdHocResult.executing(payload: form, defaultAction: 'complete');
    }
    final fields = _formFields(submit);
    final delaySec = int.tryParse(fields['delay']?.firstOrNull ?? '0') ?? 0;
    final announcement = (fields['announcement'] ?? const <String>[]).join(
      '\n',
    );
    if (announcement.isNotEmpty) {
      final headline = Element('message', {'type': 'headline', 'from': domain});
      headline.c('subject').t(restart ? 'Server restart' : 'Server shutdown');
      headline.c('body').t(announcement);
      for (final entry in _sessions.entries) {
        for (final s in entry.value) {
          final j = s.boundJid;
          if (j == null) continue;
          final copy = Element(
            'message',
            Map<String, String>.from(headline.attrs)..['to'] = j.toString(),
          );
          for (final child in headline.children) {
            if (child is Element) {
              final ec = Element(
                child.name,
                Map<String, String>.from(child.attrs),
              );
              if (child.text.isNotEmpty) ec.t(child.text);
              copy.appendChild(ec);
            }
          }
          _deliverToJid(j, copy);
        }
      }
    }
    Timer(Duration(seconds: delaySec.clamp(0, 3600)), () {
      if (restart) {
        events.emit('restart', null);
      } else {
        events.emit('shutdown', null);
      }
      unawaited(close());
    });
    return AdHocResult.completed(
      noteType: 'info',
      noteText: restart
          ? 'restart scheduled in ${delaySec}s'
          : 'shutdown scheduled in ${delaySec}s',
    );
  }

  /// True when [from] is blocked by the current black/white list.
  /// Match is exact on either the bare JID or the bare domain.
  bool _isBlocked(JID from) {
    final bare = from.bare().toString();
    final dom = from.domain;
    if (_whitelist.isNotEmpty) {
      return !(_whitelist.contains(bare) || _whitelist.contains(dom));
    }
    return _blacklist.contains(bare) || _blacklist.contains(dom);
  }

  /// Number of currently-bound local sessions whose bound JID is
  /// blocked by the current black/white list. Used after a list edit
  /// to kick newly-blocked users.
  int _kickBlockedSessions() {
    var killed = 0;
    for (final entry in _sessions.entries.toList()) {
      for (final s in entry.value.toList()) {
        final j = s.boundJid;
        if (j != null && _isBlocked(j)) {
          unawaited(s.closeWithStreamError('policy-violation'));
          killed++;
        }
      }
    }
    return killed;
  }

  /// XEP-0133 §4.10 / §4.11 shared form for #edit-blacklist and
  /// #edit-whitelist. The form's only field is a text-multi list
  /// pre-filled with the current entries; on submit it replaces the
  /// active set wholesale and kicks any newly-blocked local sessions.
  AdHocResult _editBlockList(Element cmd, {required bool whitelist}) {
    final field = whitelist ? 'whitelistjids' : 'blacklistjids';
    final label = whitelist
        ? 'The whitelist (JIDs or domains)'
        : 'The blacklist (JIDs or domains)';
    final target = whitelist ? _whitelist : _blacklist;
    final submit = cmd.getChild('x', nsXData);
    if (submit == null || submit.attrs['type'] != 'submit') {
      final form = Element('x', {'xmlns': nsXData, 'type': 'form'});
      form
          .c('title')
          .t(whitelist ? 'Editing the Whitelist' : 'Editing the Blacklist');
      form
          .c('field', {'var': 'FORM_TYPE', 'type': 'hidden'})
          .c('value')
          .t(nsAdmin);
      final f = form.c('field', {
        'var': field,
        'type': 'text-multi',
        'label': label,
      });
      final current = target.toList()..sort();
      for (final v in current) {
        f.c('value').t(v);
      }
      return AdHocResult.executing(payload: form, defaultAction: 'complete');
    }
    final fields = _formFields(submit);
    final values = fields[field] ?? const <String>[];
    target
      ..clear()
      ..addAll(values.where((v) => v.isNotEmpty));
    final killed = _kickBlockedSessions();
    return AdHocResult.completed(
      noteType: 'info',
      noteText: whitelist
          ? 'whitelist updated (${target.length} entries, $killed session(s) kicked)'
          : 'blacklist updated (${target.length} entries, $killed session(s) kicked)',
    );
  }

  /// Extract `<field var='X'><value>...</value>*</field>` entries from
  /// a submitted XEP-0004 data form into a `var → [values]` map. Empty
  /// `<value/>` children are dropped.
  Map<String, List<String>> _formFields(Element submit) {
    final out = <String, List<String>>{};
    for (final f in submit.getChildren('field')) {
      final v = f.attrs['var'];
      if (v == null) continue;
      final vals = f
          .getChildren('value')
          .map((e) => e.text)
          .where((s) => s.isNotEmpty)
          .toList();
      out[v] = vals;
    }
    return out;
  }

  /// Close every bound stream for [bareJid] with `<stream:error>` carrying
  /// [condition], returning the number of streams torn down. Used by the
  /// XEP-0133 delete-user / end-user-session admin commands.
  int _endSessionsFor(JID bareJid, String condition) {
    final list = _sessions[bareJid.toString()];
    if (list == null || list.isEmpty) return 0;
    final snapshot = List<ServerStream>.from(list);
    for (final s in snapshot) {
      unawaited(s.closeWithStreamError(condition));
    }
    return snapshot.length;
  }

  /// Public alias for [_endSessionsFor]: tear down every live stream
  /// bound to [bareJid] with the supplied stream-error [condition]
  /// (default `policy-violation`). Returns the number of streams
  /// closed. Used by the admin REST surface (DELETE /api/sessions/{jid}).
  int kickSessions(JID bareJid, {String condition = 'policy-violation'}) =>
      _endSessionsFor(bareJid.bare(), condition);

  /// XEP-0050 command runner. Single-step handlers ([AdHocCommand.execute])
  /// always reply `status='completed'`. Multi-stage handlers
  /// ([AdHocCommand.executeStaged]) drive a wizard: the server mints
  /// a `sessionid` on the first execute, threads it (and the client's
  /// `action`) through subsequent IQs, and emits `<actions/>` listing
  /// the next allowed moves until the handler returns
  /// `completed`/`canceled`. `action='cancel'` is handled by the
  /// server itself for any active session (no handler dispatch).
  void _runAdHocCommand(JID from, String id, Element cmd) {
    final node = cmd.attrs['node'];
    final handler = node == null ? null : _adHocCommands[node];
    if (handler == null) {
      _replyIqError(from, id, 'item-not-found', 'cancel');
      return;
    }
    if (handler.adminOnly && !admins.contains(from.bare().toString())) {
      _replyIqError(from, id, 'forbidden', 'auth');
      return;
    }
    final sessionId = cmd.attrs['sessionid'];
    final action = cmd.attrs['action'];
    final fromBare = from.bare().toString();

    // Staged path.
    final staged = handler.executeStaged;
    if (staged != null) {
      _AdHocSession? session;
      String? sid = sessionId;
      if (sid != null && sid.isNotEmpty) {
        session = _adHocSessions[sid];
        if (session == null ||
            session.node != node ||
            session.requester != fromBare) {
          _replyIqError(from, id, 'bad-request', 'modify');
          return;
        }
      }

      // Server-handled cancel: tear the session down, ack, do not
      // dispatch to the handler.
      if (action == 'cancel') {
        if (sid != null) _adHocSessions.remove(sid);
        final reply = Element('iq', {
          'type': 'result',
          'id': id,
          'from': domain,
          'to': from.toString(),
        });
        reply.c('command', {
          'xmlns': nsCommands,
          'node': node!,
          if (sid != null) 'sessionid': sid,
          'status': 'canceled',
        });
        _deliverToJid(from, reply);
        return;
      }

      // First stage: mint a session id.
      if (sid == null || sid.isEmpty) {
        sid =
            'adhoc-${++_adHocSessionSeq}-'
            '${DateTime.now().microsecondsSinceEpoch}';
        session = _AdHocSession(node: node!, requester: fromBare);
        _adHocSessions[sid] = session;
      }

      AdHocResult result;
      try {
        result = staged(from, cmd, action, sid);
      } catch (_) {
        _adHocSessions.remove(sid);
        _replyIqError(from, id, 'internal-server-error', 'wait');
        return;
      }

      // Terminal: drop the session.
      if (result.status != 'executing') {
        _adHocSessions.remove(sid);
      }

      final reply = Element('iq', {
        'type': 'result',
        'id': id,
        'from': domain,
        'to': from.toString(),
      });
      final c = reply.c('command', {
        'xmlns': nsCommands,
        'node': node!,
        'sessionid': sid,
        'status': result.status,
      });
      if (result.status == 'executing' && result.actions.isNotEmpty) {
        final acts = c.c('actions', {
          if (result.defaultAction != null) 'execute': result.defaultAction!,
        });
        for (final a in result.actions) {
          acts.c(a);
        }
      }
      if (result.noteType != null && result.noteText != null) {
        c.c('note', {'type': result.noteType!}).t(result.noteText!);
      }
      if (result.payload != null) c.appendChild(result.payload!);
      _deliverToJid(from, reply);
      return;
    }

    // Single-step path (legacy).
    Element? payload;
    try {
      payload = handler.execute!(from, cmd);
    } catch (_) {
      _replyIqError(from, id, 'internal-server-error', 'wait');
      return;
    }
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': from.toString(),
    });
    final c = reply.c('command', {
      'xmlns': nsCommands,
      'node': node!,
      'status': 'completed',
      if (sessionId != null) 'sessionid': sessionId,
    });
    if (payload != null) c.appendChild(payload);
    _deliverToJid(from, reply);
  }

  void _replyMucDiscoInfo(JID requester, Element iq, JID target) {
    final id = iq.attrs['id'] ?? '';
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': target.toString(),
      'to': requester.toString(),
    });
    final q = reply.c('query', {'xmlns': nsDiscoInfo});
    if (target.local.isEmpty) {
      // MUC host: advertise the MUC component.
      q.c('identity', {
        'category': 'conference',
        'type': 'text',
        'name': 'Chatrooms',
      });
      q.c('feature', {'var': nsMuc});
      q.c('feature', {'var': nsMucUnique});
      q.c('feature', {'var': nsDiscoInfo});
      q.c('feature', {'var': nsDiscoItems});
    } else {
      // Specific room.
      q.c('identity', {
        'category': 'conference',
        'type': 'text',
        'name': target.local,
      });
      q.c('feature', {'var': nsMuc});
      q.c('feature', {'var': nsHats});
      q.c('feature', {'var': nsOccupantId});
      q.c('feature', {'var': nsAvatarData});
      q.c('feature', {'var': nsAvatarMetadata});
    }
    _deliverToJid(requester, reply);
  }

  static final Random _mucUniqueRng = Random.secure();

  /// XEP-0307 §3: reply to `<unique/>` IQ on the MUC service with a
  /// globally unique room localpart suggestion.
  void _replyMucUnique(JID requester, Element iq, JID target) {
    final id = iq.attrs['id'] ?? '';
    final bytes = List<int>.generate(16, (_) => _mucUniqueRng.nextInt(256));
    final name = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': target.toString(),
      'to': requester.toString(),
    });
    reply.c('unique', {'xmlns': nsMucUnique}).t(name);
    _deliverToJid(requester, reply);
  }

  void _replyMucDiscoItems(JID requester, Element iq, JID target) {
    final id = iq.attrs['id'] ?? '';
    final muc = mucService!;
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': target.toString(),
      'to': requester.toString(),
    });
    final q = reply.c('query', {'xmlns': nsDiscoItems});
    if (target.local.isEmpty) {
      // List rooms.
      for (final r in muc.roomJids) {
        q.c('item', {'jid': r});
      }
    } else {
      // List occupants of one room as `<item jid='room/nick'/>`.
      for (final occ in muc.occupantsOf(target.bare().toString())) {
        q.c('item', {'jid': '${target.bare()}/$occ'});
      }
    }
    _deliverToJid(requester, reply);
  }

  void _replyComponentDiscoInfo(JID requester, Element iq, XmppComponent comp) {
    final id = iq.attrs['id'] ?? '';
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': comp.host,
      'to': requester.toString(),
    });
    reply.appendChild(comp.discoInfoQuery());
    _deliverToJid(requester, reply);
  }

  void _replyComponentDiscoItems(
    JID requester,
    Element iq,
    XmppComponent comp,
  ) {
    final id = iq.attrs['id'] ?? '';
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': comp.host,
      'to': requester.toString(),
    });
    reply.c('query', {'xmlns': nsDiscoItems});
    _deliverToJid(requester, reply);
  }

  /// XEP-0065 §4: identity = `proxy/bytestreams`; advertise the
  /// bytestreams feature so initiators can discover the proxy.
  void _replySocks5DiscoInfo(JID requester, Element iq) {
    final id = iq.attrs['id'] ?? '';
    final proxy = socks5Proxy!;
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': proxy.host,
      'to': requester.toString(),
    });
    final q = reply.c('query', {'xmlns': nsDiscoInfo});
    q.c('identity', {
      'category': 'proxy',
      'type': 'bytestreams',
      'name': 'SOCKS5 Bytestreams',
    });
    q.c('feature', {'var': nsDiscoInfo});
    q.c('feature', {'var': nsBytestreams});
    _deliverToJid(requester, reply);
  }

  void _replyEmptyDiscoItems(JID requester, Element iq) {
    final id = iq.attrs['id'] ?? '';
    final from = iq.attrs['to'] ?? domain;
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': from,
      'to': requester.toString(),
    });
    reply.c('query', {'xmlns': nsDiscoItems});
    _deliverToJid(requester, reply);
  }

  // -- private XML storage (XEP-0049) -------------------------------------

  void _replyPrivateGet(JID owner, String id, Element query) {
    final ownerBare = owner.bare().toString();
    final reply = Element('iq', {
      'type': 'result',
      'id': id,
      'from': ownerBare,
      'to': owner.toString(),
    });
    final outQ = reply.c('query', {'xmlns': nsPrivate});
    for (final probe in query.children.whereType<Element>()) {
      final xmlns = probe.attrs['xmlns'] ?? '';
      // XEP-0411: synthesize legacy <storage xmlns='storage:bookmarks'>
      // from the modern PEP bookmarks:1 node if it has any items.
      if (probe.name == 'storage' && xmlns == nsBookmarks1) {
        final syn = _legacyBookmarksFromPep(ownerBare);
        if (syn != null) {
          outQ.appendChild(syn);
          continue;
        }
      }
      final stored = privateXmlStore.get(ownerBare, probe.name, xmlns);
      if (stored != null) {
        outQ.appendChild(_cloneElement(stored));
      } else {
        // Echo back an empty placeholder so clients know the slot exists.
        outQ.appendChild(Element(probe.name, {'xmlns': xmlns}));
      }
    }
    _deliverToJid(owner, reply);
  }

  void _applyPrivateSet(JID owner, String id, Element query) {
    final ownerBare = owner.bare().toString();
    for (final item in query.children.whereType<Element>()) {
      privateXmlStore.put(ownerBare, _cloneElement(item));
      // XEP-0411: mirror legacy bookmark sets into the PEP bookmarks:1
      // node so XEP-0402 clients see the same conference list.
      if (item.name == 'storage' && item.attrs['xmlns'] == nsBookmarks1) {
        _legacyBookmarksToPep(owner, ownerBare, item);
      }
    }
    _replyEmptyResult(owner, id);
  }

  /// XEP-0411: build a `<storage xmlns='storage:bookmarks'>` element
  /// from the user's PEP bookmarks:1 items. Returns `null` when the
  /// PEP node is empty (caller falls back to direct private XML).
  Element? _legacyBookmarksFromPep(String ownerBare) {
    final items = pepStore.items(ownerBare: ownerBare, node: nsBookmarks2);
    if (items.isEmpty) return null;
    final storage = Element('storage', {'xmlns': nsBookmarks1});
    for (final it in items) {
      final src = it.payload;
      if (src.name != 'conference') continue;
      final dst = Element('conference', {
        'jid': it.id,
        if (src.attrs['name'] != null) 'name': src.attrs['name']!,
        if (src.attrs['autojoin'] != null) 'autojoin': src.attrs['autojoin']!,
      });
      final nick = src.getChildText('nick');
      if (nick != null && nick.isNotEmpty) dst.c('nick').t(nick);
      final pw = src.getChildText('password');
      if (pw != null && pw.isNotEmpty) dst.c('password').t(pw);
      storage.appendChild(dst);
    }
    return storage;
  }

  /// XEP-0411: write each `<conference jid name autojoin>` child of a
  /// legacy `<storage/>` set into the modern PEP bookmarks:1 node,
  /// retracting any conferences that disappeared from the new set
  /// (legacy private-XML semantics replace the whole list).
  void _legacyBookmarksToPep(JID owner, String ownerBare, Element storage) {
    final wanted = <String, Element>{};
    for (final c in storage.getChildren('conference')) {
      final jid = c.attrs['jid'];
      if (jid == null || !_isValidJid(jid)) continue;
      final payload = Element('conference', {
        'xmlns': nsBookmarks2,
        if (c.attrs['name'] != null) 'name': c.attrs['name']!,
        if (c.attrs['autojoin'] != null) 'autojoin': c.attrs['autojoin']!,
      });
      final nick = c.getChildText('nick');
      if (nick != null && nick.isNotEmpty) payload.c('nick').t(nick);
      final pw = c.getChildText('password');
      if (pw != null && pw.isNotEmpty) payload.c('password').t(pw);
      wanted[jid] = payload;
    }
    final existing = pepStore.items(ownerBare: ownerBare, node: nsBookmarks2);
    for (final it in existing) {
      if (!wanted.containsKey(it.id)) {
        pepStore.retract(
          ownerBare: ownerBare,
          node: nsBookmarks2,
          itemId: it.id,
        );
      }
    }
    wanted.forEach((jid, payload) {
      pepStore.publish(
        ownerBare: ownerBare,
        node: nsBookmarks2,
        itemId: jid,
        payload: payload,
      );
      _broadcastPepEvent(owner, nsBookmarks2, jid, payload);
    });
  }

  // -- MAM (XEP-0313 v2, minimal: no RSM, optional 'with' filter) ---------

  void _runMamQuery(JID requester, String id, Element query) {
    final ownerBare = requester.bare().toString();
    final queryId = query.attrs['queryid'];
    String? withBare;
    DateTime? startTime;
    DateTime? endTime;
    final x = query.getChild('x', nsXData) ?? query.getChild('x');
    if (x != null) {
      // XEP-0313 §4.1: form, if present, MUST carry FORM_TYPE =
      // 'urn:xmpp:mam:2'. Anything else is a bad-request.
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
                _replyIqError(requester, id, 'bad-request', 'modify');
                return;
              }
            }
          case 'end':
            if (val != null && val.isNotEmpty) {
              endTime = DateTime.tryParse(val)?.toUtc();
              if (endTime == null) {
                _replyIqError(requester, id, 'bad-request', 'modify');
                return;
              }
            }
        }
      }
      if (formType != null && formType != nsMam) {
        _replyIqError(requester, id, 'bad-request', 'modify');
        return;
      }
    }
    var all = archive.query(ownerBare: ownerBare, withBare: withBare);
    if (startTime != null) {
      final s = startTime;
      all = all.where((e) => !e.timestamp.isBefore(s)).toList(growable: false);
    }
    if (endTime != null) {
      final e0 = endTime;
      all = all.where((e) => !e.timestamp.isAfter(e0)).toList(growable: false);
    }
    final total = all.length;

    // RSM (XEP-0059).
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
        // empty <before/> = last page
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
        'from': domain,
        'to': requester.toString(),
      });
      final result = m.c('result', {'xmlns': nsMam, 'id': entry.id});
      if (queryId != null) result.attrs['queryid'] = queryId;
      final fwd = result.c('forwarded', {'xmlns': nsForward});
      fwd.c('delay', {
        'xmlns': nsOfflineDelay,
        'from': domain,
        'stamp': entry.timestamp.toIso8601String(),
      });
      final inner = _cloneElement(entry.stanza);
      inner.attrs['xmlns'] = 'jabber:client';
      fwd.appendChild(inner);
      _deliverToJid(requester, m);
    }
    final fin = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': requester.toString(),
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
    _deliverToJid(requester, fin);
  }

  // -- XEP-0202 entity time -----------------------------------------------

  void _replyEntityTime(JID to, String id) {
    final now = DateTime.now();
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final t = iq.c('time', {'xmlns': nsEntityTime});
    t.c('tzo').t(_formatTzo(now.timeZoneOffset));
    t.c('utc').t(_formatUtc(now.toUtc()));
    _deliverToJid(to, iq);
  }

  static String _formatTzo(Duration off) {
    final sign = off.isNegative ? '-' : '+';
    final mins = off.inMinutes.abs();
    final h = (mins ~/ 60).toString().padLeft(2, '0');
    final m = (mins % 60).toString().padLeft(2, '0');
    return '$sign$h:$m';
  }

  static String _formatUtc(DateTime utc) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
        '${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:'
        '${two(utc.second)}Z';
  }

  // -- XEP-0092 software version ------------------------------------------

  void _replySoftwareVersion(JID to, String id) {
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final q = iq.c('query', {'xmlns': nsVersion});
    q.c('name').t(_softwareName);
    q.c('version').t(_softwareVersion);
    q.c('os').t(_softwareOs);
    _deliverToJid(to, iq);
  }

  // -- XEP-0191 blocking command ------------------------------------------

  void _replyBlocklist(JID to, String id) {
    final ownerBare = to.bare().toString();
    final iq = Element('iq', {
      'type': 'result',
      'id': id,
      'from': domain,
      'to': to.toString(),
    });
    final bl = iq.c('blocklist', {'xmlns': nsBlocking});
    for (final j in blockStore.list(ownerBare)) {
      bl.c('item', {'jid': j});
    }
    _deliverToJid(to, iq);
  }

  void _applyBlock(JID owner, String id, Element block) {
    final items = block
        .getChildren('item')
        .map((e) => e.attrs['jid'])
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .map((s) => parseJid(s).bare().toString())
        .toList();
    if (items.isEmpty) {
      _replyIqError(owner, id, 'bad-request', 'modify');
      return;
    }
    final ownerBare = owner.bare().toString();
    blockStore.block(ownerBare, items);
    _replyEmptyResult(owner, id);
    _pushBlock(ownerBare, items, kind: 'block');
  }

  void _applyUnblock(JID owner, String id, Element unblock) {
    final items = unblock
        .getChildren('item')
        .map((e) => e.attrs['jid'])
        .whereType<String>()
        .where((s) => s.isNotEmpty)
        .map((s) => parseJid(s).bare().toString())
        .toList();
    final ownerBare = owner.bare().toString();
    final removed = blockStore.unblock(ownerBare, items);
    _replyEmptyResult(owner, id);
    // Per XEP-0191, when unblock has no items, push an empty <unblock/>
    // ("unblocked all"). Otherwise push the removed JIDs.
    if (items.isEmpty) {
      _pushBlock(ownerBare, const <String>[], kind: 'unblock');
    } else if (removed.isNotEmpty) {
      _pushBlock(ownerBare, removed.toList(), kind: 'unblock');
    }
  }

  void _pushBlock(String ownerBare, List<String> jids, {required String kind}) {
    final sessions = _sessions[ownerBare];
    if (sessions == null) return;
    for (final s in sessions) {
      final full = s.boundJid;
      if (full == null) continue;
      final iq = Element('iq', {
        'type': 'set',
        'id': 'block-${DateTime.now().microsecondsSinceEpoch}',
        'to': full.toString(),
      });
      final el = iq.c(kind, {'xmlns': nsBlocking});
      for (final j in jids) {
        el.c('item', {'jid': j});
      }
      unawaited(s.deliver(iq));
    }
  }

  void _bounceBlocked(JID sender, Element stanza) {
    final err = stanzaErrorReply(
      stanza,
      'not-acceptable',
      'cancel',
      from: stanza.attrs['to'] ?? domain,
      application: Element('blocked', {'xmlns': nsBlockingErrors}),
    );
    _deliverToJid(sender, err);
  }

  void _bounceServiceUnavailable(JID sender, Element stanza) {
    final err = stanzaErrorReply(
      stanza,
      'service-unavailable',
      'cancel',
      from: stanza.attrs['to'] ?? domain,
    );
    _deliverToJid(sender, err);
  }

  void _bounceRemoteUnreachable(Element stanza, JID sender) {
    if (stanza.name == 'presence') {
      events.emit('drop', stanza);
      return;
    }
    final err = stanzaErrorReply(
      stanza,
      'remote-server-not-found',
      'cancel',
      from: stanza.attrs['to'] ?? domain,
    );
    _deliverToJid(sender, err);
  }

  // -- XEP-0359 unique and stable stanza ids ------------------------------

  String _nextStanzaId() =>
      'sid-${++_sidCounter}-${DateTime.now().microsecondsSinceEpoch}';

  void _stampStanzaId(Element msg) {
    for (final c in msg.childElements) {
      if (c.name == 'stanza-id' &&
          c.getNS() == nsSid &&
          c.attrs['by'] == domain) {
        return;
      }
    }
    msg.c('stanza-id', {'xmlns': nsSid, 'by': domain, 'id': _nextStanzaId()});
  }

  // -- XEP-0280 message carbons -------------------------------------------

  void _setCarbons(JID from, String id, bool enable) {
    final s = _sessionByFullJid(from);
    if (s == null) {
      _replyIqError(from, id, 'item-not-found', 'cancel');
      return;
    }
    s.carbonsEnabled = enable;
    _replyEmptyResult(from, id);
  }

  // -- XEP-0357 push notifications ----------------------------------------

  final Map<String, List<PushBinding>> _pushBindings = {};

  /// XEP-0357: enabled push bindings (service JID + node, with optional
  /// XEP-0004 publish-options form) registered by [bareJid].
  List<PushBinding> pushBindings(String bareJid) =>
      List.unmodifiable(_pushBindings[bareJid] ?? const []);

  void _enablePush(JID from, String id, Element el) {
    final svc = el.attrs['jid'];
    final node = el.attrs['node'];
    if (svc == null || svc.isEmpty || node == null || node.isEmpty) {
      _replyIqError(from, id, 'bad-request', 'modify');
      return;
    }
    final bare = from.bare().toString();
    final list = _pushBindings.putIfAbsent(bare, () => []);
    // Replace any existing binding with the same (jid, node) pair.
    list.removeWhere((b) => b.service == svc && b.node == node);
    list.add(
      PushBinding(service: svc, node: node, form: el.getChild('x', nsXData)),
    );
    _replyEmptyResult(from, id);
  }

  void _disablePush(JID from, String id, Element el) {
    final svc = el.attrs['jid'];
    if (svc == null || svc.isEmpty) {
      _replyIqError(from, id, 'bad-request', 'modify');
      return;
    }
    final node = el.attrs['node'];
    final bare = from.bare().toString();
    final list = _pushBindings[bare];
    if (list != null) {
      if (node == null || node.isEmpty) {
        list.removeWhere((b) => b.service == svc);
      } else {
        list.removeWhere((b) => b.service == svc && b.node == node);
      }
      if (list.isEmpty) _pushBindings.remove(bare);
    }
    _replyEmptyResult(from, id);
  }

  /// XEP-0357 §6: dispatch a push notification per binding for
  /// [recipientBare] after [stanza] was enqueued offline.
  void _firePush(String recipientBare, Element stanza) {
    final list = _pushBindings[recipientBare];
    if (list == null || list.isEmpty) return;
    for (final b in list) {
      events.emit('push', {
        'recipient': recipientBare,
        'service': b.service,
        'node': b.node,
        'stanza': stanza,
      });
      onPushNotification?.call(recipientBare, b, stanza);
    }
  }

  // -- XEP-0402 bookmarks 2 --

  static bool _isValidJid(String s) {
    final at = s.indexOf('@');
    if (at <= 0 || at == s.length - 1) return false;
    final domain = s.substring(at + 1);
    if (domain.contains('/') || domain.contains('@') || domain.isEmpty) {
      return false;
    }
    return true;
  }

  /// XEP-0402: snapshot of [userBare]'s bookmarked conferences as
  /// `<conference xmlns='urn:xmpp:bookmarks:1'/>` payload elements,
  /// keyed by room JID (the PEP item id).
  Map<String, Element> bookmarks2(String userBare) {
    final out = <String, Element>{};
    for (final it in pepStore.items(ownerBare: userBare, node: nsBookmarks2)) {
      out[it.id] = it.payload;
    }
    return out;
  }

  /// Decide whether [msg] is eligible for carbon forking and, if so,
  /// fork sent/received copies to other carbon-enabled resources.
  ///
  /// [deliveredResource] is the resource we sent the original to
  /// (non-null only when the message was addressed to a full JID);
  /// it is skipped from "received" forks so we don't duplicate.
  /// When [recipientBroadcast] is true, the message was already delivered
  /// to every recipient resource via bare-JID broadcast, so "received"
  /// forks are skipped entirely.
  void _forkCarbons(
    Element msg, {
    required JID sender,
    required String recipientBare,
    String? deliveredResource,
    bool recipientBroadcast = false,
  }) {
    if (msg.name != 'message') return;
    final mtype = msg.attrs['type'];
    if (mtype != null && mtype != 'chat' && mtype != 'normal') return;
    // Body-less stanzas are skipped by default (XEP-0280 §5 carbon-eligible
    // heuristic), but an explicit XEP-0334 <store/> hint forces a carbon
    // copy even for body-less payloads like XEP-0444 reactions. XEP-0353
    // §6.2 additionally requires that Jingle Message Initiation stanzas
    // (propose/proceed/reject/retract/ringing) always be carbon-eligible
    // so other resources can update their call state.
    if (msg.getChildText('body') == null &&
        !_hasHint(msg, 'store') &&
        !_hasJmiChild(msg)) {
      return;
    }
    // Already a carbon (avoid loops).
    if (msg.getChild('received', nsCarbons2) != null ||
        msg.getChild('sent', nsCarbons2) != null) {
      return;
    }
    // Sender opted out for this stanza.
    if (msg.getChild('private', nsCarbons2) != null) return;
    if (msg.getChild('no-copy', nsCarbonsRules) != null) return;

    // Sent carbons: deliver to sender's other carbon-enabled resources.
    final senderBare = sender.bare().toString();
    final senderSessions = _sessions[senderBare];
    if (senderSessions != null) {
      for (final s in senderSessions) {
        final b = s.boundJid;
        if (b == null || b.resource == sender.resource) continue;
        if (!s.carbonsEnabled) continue;
        unawaited(s.deliver(_wrapCarbon(msg, owner: b, kind: 'sent')));
      }
    }

    // Received carbons: deliver to recipient's other carbon-enabled
    // resources. Skip the resource that already received the original.
    if (recipientBroadcast) return;
    final recipSessions = _sessions[recipientBare];
    if (recipSessions != null) {
      for (final s in recipSessions) {
        final b = s.boundJid;
        if (b == null) continue;
        if (deliveredResource != null && b.resource == deliveredResource) {
          continue;
        }
        if (!s.carbonsEnabled) continue;
        unawaited(s.deliver(_wrapCarbon(msg, owner: b, kind: 'received')));
      }
    }
  }

  Element _wrapCarbon(
    Element original, {
    required JID owner,
    required String kind,
  }) {
    final wrap = Element('message', {
      'from': owner.bare().toString(),
      'to': owner.toString(),
      'type': 'chat',
    });
    final inner = wrap.c(kind, {'xmlns': nsCarbons2});
    final fwd = inner.c('forwarded', {'xmlns': nsForward});
    final copy = _cloneElement(original);
    copy.attrs['xmlns'] = 'jabber:client';
    fwd.appendChild(copy);
    return wrap;
  }

  void _archiveMessage(Element msg, String fromBare, String toBare) {
    // Skip empty receipts/chat-state pings unless an explicit XEP-0334
    // <store/> hint forces archiving (XEP-0444 reactions, XEP-0424
    // retract, etc.). A XEP-0470 <apply-to/> fastening also forces
    // archiving so MAM queries can join fastenings to their target.
    if (msg.getChildText('body') == null &&
        !_hasHint(msg, 'store') &&
        msg.getChild('apply-to', nsFasten) == null) {
      return;
    }
    String? sid;
    for (final c in msg.childElements) {
      if (c.name == 'stanza-id' &&
          c.getNS() == nsSid &&
          c.attrs['by'] == domain) {
        sid = c.attrs['id'];
        break;
      }
    }
    archive.archive(fromBare: fromBare, toBare: toBare, stanza: msg, id: sid);
  }

  // XEP-0334 message processing hints. Returns true iff [msg] carries a
  // direct child <[name] xmlns='urn:xmpp:hints'/>.
  bool _hasHint(Element msg, String name) =>
      msg.getChild(name, nsHints) != null;

  // XEP-0353 §6.2: a message is JMI-bearing iff it has any direct
  // child in the urn:xmpp:jingle-message:0 namespace. Such messages
  // are always carbon-eligible regardless of body/hint heuristics.
  bool _hasJmiChild(Element msg) {
    for (final c in msg.childElements) {
      if (c.getNS() == nsJingleMsg) return true;
    }
    return false;
  }

  // -- shared roster groups (Openfire-style) ------------------------------

  /// Effective roster for [ownerBare]: persistent items from
  /// [rosterStore] PLUS virtual `both`-subscription entries injected by
  /// [sharedRoster] for fellow members of any shared group, EXCEPT when
  /// the persistent roster already has a real entry for that contact
  /// (the real one wins so the user's name/groups are preserved).
  List<RosterItem> _effectiveRoster(String ownerBare) {
    final real = rosterStore.get(ownerBare);
    final shared = sharedRoster.effectiveItemsFor(ownerBare);
    if (shared.isEmpty) return real;
    final realJids = {for (final r in real) r.jid.bare().toString()};
    return [
      ...real,
      ...shared.where((s) => !realJids.contains(s.jid.bare().toString())),
    ];
  }

  void _onSharedRosterChange(Set<String> affected) {
    // Push the new effective roster delta to every affected user's
    // online resources.
    for (final bare in affected) {
      final list = _sessions[bare];
      if (list == null || list.isEmpty) continue;
      final items = _effectiveRoster(bare);
      final push = Element('iq', {
        'to': bare,
        'type': 'set',
        'id': 'shared-roster-${_nextStanzaId()}',
      });
      final q = push.c('query', {
        'xmlns': nsRoster,
        'ver': rosterStore.version(bare),
      });
      for (final it in items) {
        q.appendChild(it.toXml());
      }
      for (final s in list) {
        unawaited(s.deliver(_cloneElement(push)));
      }
    }
  }

  // -- presence ------------------------------------------------------------

  void _handleSelfPresence(Element presence, JID from) {
    final type = presence.attrs['type'];
    final isAvailable = type == null;
    final isUnavailable = type == 'unavailable';
    final wasAvailable = _lastPresence.containsKey(from.toString());
    if (isAvailable) {
      _stampVCardPhoto(presence, from.bare().toString());
      _lastPresence[from.toString()] = presence;
    } else if (isUnavailable) {
      _lastPresence.remove(from.toString());
    }

    final bareKey = from.bare().toString();

    // (1) Broadcast to user's other bound resources.
    final own = _sessions[bareKey];
    if (own != null) {
      for (final s in own) {
        if (s.boundJid == from) continue;
        unawaited(s.deliver(presence));
      }
    }

    if (!isAvailable && !isUnavailable) return;

    // (2) Broadcast to roster contacts subscribed to us (from/both).
    for (final it in _effectiveRoster(bareKey)) {
      if (it.subscription == Subscription.from ||
          it.subscription == Subscription.both) {
        _deliverToJid(it.jid, presence);
      }
    }

    // (3) On the first available presence of this resource, deliver any
    // cached presence from contacts we're subscribed to (to/both). This
    // is the local equivalent of a presence probe.
    if (isAvailable && !wasAvailable) {
      // (3a) Flush offline messages queued for our bare JID.
      final queued = offlineStore.drain(bareKey);
      if (queued.isNotEmpty) {
        final s = _sessionByFullJid(from);
        if (s != null) {
          for (final m in queued) {
            m.attrs['to'] = from.toString();
            // XEP-0203 §4.1: 'from' identifies the entity that delayed
            // delivery — here, this server — so the client can tell
            // it apart from in-line client-set delays.
            final delay = m.getChild('delay', nsOfflineDelay);
            if (delay != null && delay.attrs['from'] == null) {
              delay.attrs['from'] = domain;
            }
            unawaited(s.deliver(m));
          }
        }
      }
      // (3b) RFC 6121 §3.1.3: re-deliver any pending inbound subscription
      // requests that arrived while we were offline. Entries persist
      // until we answer with subscribed / unsubscribed, so a client that
      // ignores a request will see it again on next login.
      final pending = pendingSubscriptionsStore.pending(bareKey);
      if (pending.isNotEmpty) {
        for (final reqBare in List<String>.from(pending)) {
          final p = Element('presence', {
            'type': 'subscribe',
            'from': reqBare,
            'to': bareKey,
          });
          _deliverToJid(from, p);
        }
      }
      for (final it in _effectiveRoster(bareKey)) {
        if (it.subscription != Subscription.to &&
            it.subscription != Subscription.both) {
          continue;
        }
        final contactSessions = _sessions[it.jid.toString()];
        if (contactSessions == null) continue;
        for (final cs in contactSessions) {
          final cJid = cs.boundJid;
          if (cJid == null) continue;
          final last = _lastPresence[cJid.toString()];
          if (last == null) continue;
          final p = _clonePresence(last, fromJid: cJid, toJid: from);
          _deliverToJid(from, p);
        }
      }
      // XEP-0163 §3: push our last PEP item per node to every contact
      // subscribed to our presence (sub=from/both) that is online.
      _replayPepToSubscribers(from);
      // XEP-0163 §3 (other direction): deliver the last PEP item of every
      // node our contacts (sub=to/both) own, to us.
      _replayContactsPepToMe(from);
    }
  }

  /// Push last item per PEP node of each contact with sub=to/both to
  /// [me], who has just become available.
  void _replayContactsPepToMe(JID me) {
    final meBare = me.bare().toString();
    for (final it in _effectiveRoster(meBare)) {
      if (it.subscription != Subscription.to &&
          it.subscription != Subscription.both) {
        continue;
      }
      final contactBare = it.jid.bare().toString();
      for (final node in pepStore.nodes(contactBare)) {
        final items = pepStore.items(
          ownerBare: contactBare,
          node: node,
          max: 1,
        );
        if (items.isEmpty) continue;
        final last = items.last;
        final msg = Element('message', {
          'from': contactBare,
          'to': meBare,
          'type': 'headline',
        });
        final event = msg.c('event', {'xmlns': nsPubsubEvent});
        final outItems = event.c('items', {'node': node});
        final ie = outItems.c('item', {'id': last.id});
        ie.appendChild(_cloneElement(last.payload));
        _deliverToJid(me, msg);
      }
    }
  }

  void _handlePresenceSubscription(Element pres, JID sender, String type) {
    final toAttr = pres.attrs['to'];
    if (toAttr == null || toAttr.isEmpty) return;
    final contactBare = parseJid(toAttr).bare();
    final senderBare = sender.bare();
    if (contactBare.toString() == senderBare.toString()) {
      return; // ignore self-subscription
    }

    // Sliding-window per-sender rate limit on subscription stanzas
    // (RFC 6121 §3.1 + XEP-0016 §3 spirit). Drops on exceed; counted
    // for all four subscription types so a flap-loop is also caught.
    if (!_recordSubscription(senderBare.toString())) {
      events.emit('subscribe-throttle', pres);
      return;
    }

    // Server stamps both addresses to bare JIDs (RFC 6121 §3.1.3).
    pres.attrs['from'] = senderBare.toString();
    pres.attrs['to'] = contactBare.toString();

    final sBare = senderBare.toString();
    final cBare = contactBare.toString();

    switch (type) {
      case 'subscribe':
        // RFC 6121 §3.1.5: create/refresh roster item on sender's side
        // with ask='subscribe' (unless already subscribed to contact),
        // then route the request to the contact.
        _markAskSubscribe(sBare, contactBare, set: true);
        // RFC 6121 §3.1.3: record the request so it can be re-delivered
        // on the contact's next available presence (even if the contact
        // is online right now — the request stays pending until they
        // answer with subscribed / unsubscribed).
        pendingSubscriptionsStore.add(cBare, sBare);
        _deliverToJid(contactBare, pres);
        // XEP-0379 §6: if the request carries a valid <preauth/> token
        // issued by the contact, the contact's server auto-approves on
        // the contact's behalf and burns the token.
        if (contactBare.domain == domain) {
          final preauth = pres.getChild('preauth', nsPars);
          final tok = preauth?.attrs['token'];
          if (tok != null && _parsTokens[tok] == cBare) {
            _parsTokens.remove(tok);
            final approved = Element('presence', {
              'type': 'subscribed',
              'from': cBare,
              'to': sBare,
            });
            _handlePresenceSubscription(approved, contactBare, 'subscribed');
          }
        }
      case 'subscribed':
        // Sender (contact-side B) approves; update both rosters and route.
        // RFC 6121 §3.1.6: clear ask='subscribe' on requester's roster
        // since the request is now fulfilled.
        _bumpSubscription(
          ownerBare: sBare,
          contactJid: contactBare,
          map: _applySubscribed,
          createIfMissing: true,
        );
        _bumpSubscription(
          ownerBare: cBare,
          contactJid: senderBare,
          map: _applySubscribedRemote,
          createIfMissing: true,
          clearAsk: true,
        );
        // The contact answered — drop any pending record on their side.
        pendingSubscriptionsStore.remove(sBare, cBare);
        _deliverToJid(contactBare, pres);
        // Send sender's (B's) current presence to recipient's (A's) sessions.
        _broadcastLastPresenceFrom(senderBare, toBare: contactBare);
      case 'unsubscribe':
        // Sender (A) cancels their subscription to contact (B).
        _bumpSubscription(
          ownerBare: sBare,
          contactJid: contactBare,
          map: _applyUnsubscribe,
          createIfMissing: false,
          clearAsk: true,
        );
        _bumpSubscription(
          ownerBare: cBare,
          contactJid: senderBare,
          map: _applyUnsubscribeRemote,
          createIfMissing: false,
        );
        _deliverToJid(contactBare, pres);
      case 'unsubscribed':
        // Sender (B) revokes contact's (A's) subscription to them.
        // RFC 6121 §3.2.2: clear ask on contact's (A's) roster since the
        // pending request is now denied.
        _bumpSubscription(
          ownerBare: sBare,
          contactJid: contactBare,
          map: _applyUnsubscribed,
          createIfMissing: false,
        );
        _bumpSubscription(
          ownerBare: cBare,
          contactJid: senderBare,
          map: _applyUnsubscribedRemote,
          createIfMissing: false,
          clearAsk: true,
        );
        // Denial / cancellation — drop the pending record too.
        pendingSubscriptionsStore.remove(sBare, cBare);
        _deliverToJid(contactBare, pres);
    }
  }

  /// RFC 6121 §4.3: answer a `<presence type='probe'/>` on behalf of the
  /// addressed bare JID. If the prober has from/both subscription on the
  /// contact's roster, reply with each available resource's last presence
  /// (rewritten to from=full-resource, to=prober-full). Otherwise reply
  /// with `<presence type='unsubscribed'/>` from the bare JID.
  void _handlePresenceProbe(Element pres, JID prober) {
    final toAttr = pres.attrs['to'];
    if (toAttr == null || toAttr.isEmpty) return;
    final contactJid = parseJid(toAttr);
    final contactBare = contactJid.bare();
    final cBareStr = contactBare.toString();
    final proberBareStr = prober.bare().toString();
    final item = rosterStore.getItem(cBareStr, proberBareStr);
    final allowed =
        item != null &&
        (item.subscription == Subscription.from ||
            item.subscription == Subscription.both);
    if (!allowed) {
      final reject = Element('presence', {
        'from': cBareStr,
        'to': prober.toString(),
        'type': 'unsubscribed',
      });
      _deliverToJid(prober, reject);
      return;
    }
    final sessions = _sessions[cBareStr];
    if (sessions == null || sessions.isEmpty) {
      // Contact is offline: per §4.3 the server SHOULD reply with an
      // unavailable presence (with last-seen if known, but we keep it
      // minimal here).
      final unavail = Element('presence', {
        'from': cBareStr,
        'to': prober.toString(),
        'type': 'unavailable',
      });
      _deliverToJid(prober, unavail);
      return;
    }
    for (final s in sessions) {
      final fullJid = s.boundJid;
      if (fullJid == null) continue;
      final last = _lastPresence[fullJid.toString()];
      if (last == null) continue;
      final reply = _clonePresence(last, fromJid: fullJid, toJid: prober);
      _deliverToJid(prober, reply);
    }
  }

  /// RFC 6121 §3.1.5: stamp ask='subscribe' on owner's roster entry for
  /// [contactJid] (creating a fresh `none` item if missing) and push the
  /// updated item to the owner's interested resources. If the owner is
  /// already subscribed (to/both) to the contact, nothing changes.
  void _markAskSubscribe(
    String ownerBare,
    JID contactJid, {
    required bool set,
  }) {
    final cBare = contactJid.toString();
    var existing = rosterStore.getItem(ownerBare, cBare);
    if (existing == null) {
      if (!set) return;
      existing = RosterItem(
        jid: contactJid,
        subscription: Subscription.none,
        askSubscribe: true,
      );
      rosterStore.put(ownerBare, existing);
      _pushRosterItem(ownerBare, existing);
      return;
    }
    if (existing.subscription == Subscription.to ||
        existing.subscription == Subscription.both) {
      // Already subscribed; no ask state needed.
      if (existing.askSubscribe) {
        existing.askSubscribe = false;
        rosterStore.put(ownerBare, existing);
        _pushRosterItem(ownerBare, existing);
      }
      return;
    }
    if (existing.askSubscribe == set) return;
    existing.askSubscribe = set;
    rosterStore.put(ownerBare, existing);
    _pushRosterItem(ownerBare, existing);
  }

  void _bumpSubscription({
    required String ownerBare,
    required JID contactJid,
    required Subscription Function(Subscription) map,
    required bool createIfMissing,
    bool clearAsk = false,
  }) {
    final cBare = contactJid.toString();
    final existing = rosterStore.getItem(ownerBare, cBare);
    if (existing == null) {
      if (!createIfMissing) return;
      final newSub = map(Subscription.none);
      if (newSub == Subscription.none) return;
      final ri = RosterItem(jid: contactJid, subscription: newSub);
      rosterStore.put(ownerBare, ri);
      _pushRosterItem(ownerBare, ri);
      return;
    }
    final newSub = map(existing.subscription);
    final wasAsk = existing.askSubscribe;
    final nextAsk = clearAsk ? false : wasAsk;
    if (newSub == existing.subscription && nextAsk == wasAsk) return;
    existing.subscription = newSub;
    existing.askSubscribe = nextAsk;
    rosterStore.put(ownerBare, existing);
    _pushRosterItem(ownerBare, existing);
  }

  void _broadcastLastPresenceFrom(JID ofBare, {required JID toBare}) {
    final ofSessions = _sessions[ofBare.toString()];
    if (ofSessions == null) return;
    final toSessions = _sessions[toBare.toString()];
    if (toSessions == null) return;
    for (final ofS in ofSessions) {
      final ofJid = ofS.boundJid;
      if (ofJid == null) continue;
      final last = _lastPresence[ofJid.toString()];
      if (last == null) continue;
      for (final rS in toSessions) {
        final rJid = rS.boundJid;
        if (rJid == null) continue;
        final p = _clonePresence(last, fromJid: ofJid, toJid: rJid);
        unawaited(rS.deliver(p));
      }
    }
  }

  static Subscription _applySubscribed(Subscription s) => switch (s) {
    Subscription.none => Subscription.from,
    Subscription.to => Subscription.both,
    _ => s,
  };

  static Subscription _applySubscribedRemote(Subscription s) => switch (s) {
    Subscription.none => Subscription.to,
    Subscription.from => Subscription.both,
    _ => s,
  };

  static Subscription _applyUnsubscribed(Subscription s) => switch (s) {
    Subscription.from => Subscription.none,
    Subscription.both => Subscription.to,
    _ => s,
  };

  static Subscription _applyUnsubscribedRemote(Subscription s) => switch (s) {
    Subscription.to => Subscription.none,
    Subscription.both => Subscription.from,
    _ => s,
  };

  static Subscription _applyUnsubscribe(Subscription s) => switch (s) {
    Subscription.to => Subscription.none,
    Subscription.both => Subscription.from,
    _ => s,
  };

  static Subscription _applyUnsubscribeRemote(Subscription s) => switch (s) {
    Subscription.from => Subscription.none,
    Subscription.both => Subscription.to,
    _ => s,
  };

  Element _clonePresence(
    Element src, {
    required JID fromJid,
    required JID toJid,
  }) {
    final p = Element('presence', Map.of(src.attrs));
    p.attrs['from'] = fromJid.toString();
    p.attrs['to'] = toJid.toString();
    for (final c in src.children) {
      if (c is Element) {
        p.appendChild(_cloneElement(c));
      } else if (c is String) {
        p.t(c);
      }
    }
    return p;
  }

  Element _cloneElement(Element src) {
    final el = Element(src.name, Map.of(src.attrs));
    for (final c in src.children) {
      if (c is Element) {
        el.appendChild(_cloneElement(c));
      } else if (c is String) {
        el.t(c);
      }
    }
    return el;
  }

  // -- helpers -------------------------------------------------------------

  void _deliverToJid(JID jid, Element stanza) {
    final list = _sessions[jid.bare().toString()];
    if (list != null && list.isNotEmpty) {
      if (jid.resource.isNotEmpty) {
        for (final s in list) {
          if (s.boundJid?.resource == jid.resource) {
            unawaited(s.deliver(stanza));
            return;
          }
        }
        return;
      }
      for (final s in list) {
        unawaited(s.deliver(stanza));
      }
      return;
    }
    // No local session: try a peer node in the cluster (C104). The
    // cluster transport targets only peers that have advertised a
    // binding for this bare JID, so this is a no-op when the recipient
    // really is offline.
    final remote = clusterRouter;
    if (remote != null && remote.hasRemoteBinding(jid.bare().toString())) {
      if (stanza.attrs['to'] == null) stanza.attrs['to'] = jid.toString();
      unawaited(remote.deliver(stanza));
    }
  }

  ServerStream? _sessionByFullJid(JID full) {
    final list = _sessions[full.bare().toString()];
    if (list == null) return null;
    for (final s in list) {
      if (s.boundJid?.resource == full.resource) return s;
    }
    return null;
  }

  Future<void> close() async {
    final ss = _ss;
    _ss = null;
    if (ss != null) await ss.close();
    // RFC 6120 §4.9.3.23: tell every live peer why we're disconnecting.
    // Snapshot first because closeWithStreamError removes from _allStreams.
    final live = _allStreams.toList();
    _allStreams.clear();
    _sessions.clear();
    _lastPresence.clear();
    for (final s in live) {
      try {
        await s.closeWithStreamError('system-shutdown');
      } catch (_) {
        await s.close();
      }
    }
  }
}

/// XEP-0357 push-notification binding registered by a client via
/// <enable xmlns='urn:xmpp:push:0' jid='\' node='\'/>.
class PushBinding {
  PushBinding({required this.service, required this.node, this.form});
  final String service;
  final String node;
  final Element? form;
}

/// XEP-0337 Event Logging payload. Passed to [Server.logEvent], which
/// renders it as a `<log xmlns='urn:xmpp:eventlog'/>` element and
/// fans it out to admins as a `<message type='headline'>`. All
/// attributes besides [id] and [timestamp] are optional and omitted
/// from the wire form when null.
class EventLog {
  EventLog({
    required this.id,
    required this.timestamp,
    this.type,
    this.level,
    this.object,
    this.subject,
    this.facility,
    this.module,
    this.message,
    this.tags = const <String, String>{},
  });
  final String id;
  final DateTime timestamp;

  /// XEP-0337 §4.1 event class (e.g. 'monitor', 'control', 'security').
  final String? type;

  /// XEP-0337 §4.1 severity ('emerg', 'alert', 'crit', 'err', 'warning',
  /// 'notice', 'info', 'debug').
  final String? level;
  final String? object;
  final String? subject;
  final String? facility;
  final String? module;
  final String? message;
  final Map<String, String> tags;
}
