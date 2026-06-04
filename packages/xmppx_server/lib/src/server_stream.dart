import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:xmppx_connection/xmppx_connection.dart';
import 'package:xmppx_connection_tcp/xmppx_connection_tcp.dart';
import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_id/xmppx_id.dart';
import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_sasl_scram_sha1/xmppx_sasl_scram_sha1.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'user_store.dart';

const String _nsStream = 'http://etherx.jabber.org/streams';
const String _nsSasl = 'urn:ietf:params:xml:ns:xmpp-sasl';
const String _nsSasl2 = 'urn:xmpp:sasl:2';
const String _nsBind = 'urn:ietf:params:xml:ns:xmpp-bind';
const String _nsBind2 = 'urn:xmpp:bind:0';
const String _nsFast0 = 'urn:xmpp:fast:0';
const String _nsStartTls = 'urn:ietf:params:xml:ns:xmpp-tls';
const String _nsRegister = 'jabber:iq:register';
const String _nsRegisterFeature = 'http://jabber.org/features/iq-register';
const String _nsSm3 = 'urn:xmpp:sm:3';
const String _nsCsi = 'urn:xmpp:csi:0';
const String _nsRosterVer = 'urn:xmpp:features:rosterver';

/// Stages of one server-side client session.
enum ServerStreamState {
  /// Awaiting the initial `<stream:stream>` from the client.
  awaitingHeader,

  /// Header received; STARTTLS advertised; awaiting `<starttls/>`.
  awaitingStartTls,

  /// Header received, features advertised, awaiting SASL.
  authenticating,

  /// SASL success sent, awaiting restart header.
  awaitingRestartHeader,

  /// Restart header received, bind feature advertised, awaiting bind iq.
  binding,

  /// Resource bound; routing stanzas.
  online,

  /// Stream closing or closed.
  closing,
  closed,
}

/// Function the server calls once a session is bound, to deliver stanzas
/// originating from this stream.
typedef StanzaRouteFn = void Function(Element stanza, JID from);

/// XEP-0198 §5: callback supplied by the Server so a freshly-authed
/// stream can locate a parked resumable stream by SM id + user.
typedef ResumeLookup = ServerStream? Function(String previd, String user);

/// XEP-0198 §5: callback fired after a successful resumption so the
/// Server can swap [oldStream] for [newStream] in its session map.
typedef ResumeAdopted =
    void Function(ServerStream oldStream, ServerStream newStream);

/// Drives the server side of one accepted client socket through:
/// stream header → PLAIN → restart → bind → online.
class ServerStream {
  ServerStream({
    required this.transport,
    required this.domain,
    required this.userStore,
    StanzaRouteFn? onStanza,
    String namespace = 'jabber:client',
    SecurityContext? tlsContext,
    bool tlsRequired = true,
    bool inBandRegistration = false,
    ResumeLookup? resumeLookup,
    ResumeAdopted? onResumed,
    int maxStanzaSize = 262144,
    bool Function()? authAllowed,
    void Function()? recordAuthFailure,
    String? redirectTo,
    Duration smAckRequestInterval = Duration.zero,
    Duration smAckTimeout = const Duration(seconds: 30),
    bool allowAnonymous = false,
  }) : _ns = namespace,
       _onStanza = onStanza,
       _tlsContext = tlsContext,
       _tlsRequired = tlsRequired,
       _inBandRegistration = inBandRegistration,
       _resumeLookup = resumeLookup,
       _onResumed = onResumed,
       _maxStanzaSize = maxStanzaSize,
       _authAllowed = authAllowed,
       _recordAuthFailure = recordAuthFailure,
       _redirectTo = redirectTo,
       _allowAnonymous = allowAnonymous,
       _smAckRequestInterval = smAckRequestInterval,
       _smAckTimeout = smAckTimeout {
    _attach();
  }

  final Transport transport;
  final String domain;
  final UserStore userStore;
  final String _ns;
  final SecurityContext? _tlsContext;
  final bool _tlsRequired;
  final bool _inBandRegistration;
  final ResumeLookup? _resumeLookup;
  final ResumeAdopted? _onResumed;
  final int _maxStanzaSize;
  final bool Function()? _authAllowed;
  final void Function()? _recordAuthFailure;
  final String? _redirectTo;
  final bool _allowAnonymous;
  int _pendingBytes = 0;
  StanzaRouteFn? _onStanza;
  set onStanza(StanzaRouteFn fn) => _onStanza = fn;

  /// XEP-0280 carbons: forwarded copies of 1:1 messages are sent to this
  /// resource once enabled by the client via an iq:set.
  bool carbonsEnabled = false;

  /// XEP-0198 stream management state.
  bool _smEnabled = false;
  String? _smId;
  // -- XEP-0352 Client State Indication
  bool _csiActive = true;
  final List<Element> _csiDeferred = [];
  bool get csiActive => _csiActive;
  int get csiDeferredCount => _csiDeferred.length;
  // XEP-0198 §4: counters are 32-bit unsigned that wrap to 0 at 2^32.
  int _smInbound = 0;
  int _smOutbound = 0;
  // Last 'h' value the client has acknowledged from us; used together
  // with modular arithmetic to validate incoming <a h=N/> and reject
  // bogus counts per XEP-0198 §8.
  int _smLastAckedH = 0;
  bool _smResumable = false;
  final List<({int seq, Element el})> _smUnacked = [];
  static const int _smMod = 0x100000000;
  /// XEP-0198 server-side ack-request scheduler (C27). When > 0 the
  /// server periodically sends `<r/>` after SM is enabled, and tears
  /// the stream down with `<connection-timeout/>` if no `<a/>` arrives
  /// within `_smAckTimeout`. Zero disables (default; opt-in).
  final Duration _smAckRequestInterval;
  final Duration _smAckTimeout;
  Timer? _smPingTimer;
  Timer? _smAckDeadline;
  bool get smEnabled => _smEnabled;
  bool get smResumable => _smResumable;
  String? get smId => _smId;
  int get smInbound => _smInbound;
  int get smOutbound => _smOutbound;
  int get smUnackedCount => _smUnacked.length;

  final Emitter events = Emitter();

  Parser _parser = Parser();
  late StreamSubscription<String> _bytesSub;

  ServerStreamState _state = ServerStreamState.awaitingHeader;
  ServerStreamState get state => _state;

  String? _authedUser;
  String? _userAgentId;
  String? get userAgentId => _userAgentId;
  JID? _boundJid;
  JID? get boundJid => _boundJid;

  /// SCRAM-SHA-1 server state, populated on `<auth mechanism='SCRAM-SHA-1'>`.
  ScramServerExchange? _scram;

  /// Whatever stream:stream we last emitted; used as parent for outgoing
  /// elements so prefix inheritance is semantically correct.
  Element? _outRoot;

  // -- wiring --------------------------------------------------------------

  void _attach() {
    _attachParserCallbacks();
    _bytesSub = transport.incoming
        .cast<List<int>>()
        .transform(const Utf8Decoder(allowMalformed: false))
        .listen(
          (s) {
            try {
              _pendingBytes += s.length;
              _parser.write(s);
            } catch (e) {
              // Parser.write may rethrow after invoking onError; we've
              // already reacted via _onParserError so swallow here to
              // keep the listen subscription alive long enough for the
              // outbound `<stream:error>` write to flush.
              _onParserError(e);
              return;
            }
            // RFC 6120 §4.9.3.14: bound the parser's in-flight buffer
            // so a malicious client can't OOM the server with a single
            // unterminated element.
            if (_pendingBytes > _maxStanzaSize && !_policyViolated) {
              _policyViolated = true;
              unawaited(
                _streamErrorAndClose(
                  'policy-violation',
                  text: 'stanza exceeds maximum size of $_maxStanzaSize chars',
                ),
              );
            }
          },
          onError: (Object e, StackTrace _) => events.emit('error', e),
          onDone: _onTransportDone,
        );
  }

  bool _policyViolated = false;

  void _attachParserCallbacks() {
    _parser.onStart = _onClientHeader;
    _parser.onElement = _onClientElement;
    _parser.onEnd = _onClientEnd;
    _parser.onError = _onParserError;
  }

  void _resetParser() {
    _parser.onStart = null;
    _parser.onElement = null;
    _parser.onEnd = null;
    _parser.onError = null;
    _parser = Parser();
    _attachParserCallbacks();
  }

  // -- state ---------------------------------------------------------------

  void _setState(ServerStreamState s) {
    if (_state == s) return;
    _state = s;
    events.emit('state', s);
  }

  // -- inbound -------------------------------------------------------------

  Future<void> _onClientHeader(Element clientRoot) async {
    // Header consumed — subtract its approximate size so leftover bytes
    // in the same chunk (a malicious client may coalesce a giant body
    // behind the header) remain counted toward the in-flight cap.
    _pendingBytes -= clientRoot.toString().length;
    if (_pendingBytes < 0) _pendingBytes = 0;
    // Always emit our response `<stream:stream>` first so any error we
    // raise has a properly opened stream context (RFC 6120 §4.9.1.1).
    final hdr = Element('stream:stream', {
      'from': domain,
      'id': stanzaId(12),
      'version': '1.0',
      'xmlns': _ns,
      'xmlns:stream': _nsStream,
    });
    _outRoot = hdr;
    await _writeRaw("<?xml version='1.0'?>${hdr.openTag()}");

    // RFC 6120 §4.9.3.16: if configured, redirect every new stream to
    // another host BEFORE any further policy checks. The condition
    // element's text carries the new authority (`host` or `host:port`).
    if (_redirectTo != null && _redirectTo.isNotEmpty) {
      await _streamErrorAndClose('see-other-host',
          conditionText: _redirectTo);
      return;
    }

    final to = clientRoot.attrs['to'];
    if (to != null && to.isNotEmpty && to != domain) {
      await _streamErrorAndClose('host-unknown');
      return;
    }
    final version = clientRoot.attrs['version'];
    if (version != null && version.isNotEmpty && version != '1.0') {
      // RFC 6120 §4.7.5 / §4.9.3.26.
      await _streamErrorAndClose(
        'unsupported-version',
        text: 'only RFC 6120 version 1.0 is supported',
      );
      return;
    }
    if (_tlsContext != null && !transport.isSecure) {
      await _sendFeatures(_startTlsFeatures());
      _setState(ServerStreamState.awaitingStartTls);
    } else if (_authedUser == null) {
      await _sendFeatures(_authFeatures());
      _setState(ServerStreamState.authenticating);
    } else {
      await _sendFeatures(_bindFeatures());
      _setState(ServerStreamState.binding);
    }
  }

  Future<void> _onClientElement(Element el) async {
    // Approximate bytes consumed by this stanza so the in-flight
    // buffer accounting stays accurate when multiple stanzas share a
    // chunk; underestimating is fine, the next chunk will flush.
    final consumed = el.toString().length;
    _pendingBytes -= consumed;
    if (_pendingBytes < 0) _pendingBytes = 0;
    try {
      switch (_state) {
        case ServerStreamState.awaitingStartTls:
          await _handleStartTls(el);
        case ServerStreamState.authenticating:
          await _handleSasl(el);
        case ServerStreamState.binding:
          await _handleBind(el);
        case ServerStreamState.online:
          _routeOutbound(el);
        case ServerStreamState.awaitingHeader:
        case ServerStreamState.awaitingRestartHeader:
        case ServerStreamState.closing:
        case ServerStreamState.closed:
          // unexpected pre-header stanza — ignore
          break;
      }
    } catch (e) {
      events.emit('error', e);
    }
  }

  Future<void> _handleStartTls(Element el) async {
    if (!el.isA('starttls', _nsStartTls)) {
      await _writeRaw('<failure xmlns="$_nsStartTls"/>');
      await close();
      return;
    }
    final t = transport;
    if (t is! TcpTransport) {
      await _writeRaw('<failure xmlns="$_nsStartTls"/>');
      await close();
      return;
    }
    await _writeRaw('<proceed xmlns="$_nsStartTls"/>');
    await t.upgradeServer(_tlsContext!);
    // Same StreamController feeds the parser; reset parser to expect a
    // fresh `<stream:stream>` header on the now-secure channel.
    _resetParser();
    _setState(ServerStreamState.awaitingHeader);
  }

  Future<void> _handleSasl(Element el) async {
    // XEP-0077 in-band registration: pre-auth iq with `jabber:iq:register`
    // is handled here when enabled (it must work without authentication).
    if (_inBandRegistration && el.name == 'iq') {
      final q = el.getChild('query', _nsRegister);
      if (q != null) {
        await _handleRegisterIq(el, q);
        return;
      }
    }
    // XEP-0388 SASL2: single-round auth + inline XEP-0386 Bind 2 + XEP-0484
    // FAST token issuance / consumption. Detected by the sasl:2 namespace.
    if (el.isA('authenticate', _nsSasl2)) {
      if (_authAllowed != null && !_authAllowed()) {
        await _sasl2Failure('not-authorized');
        await _streamErrorAndClose('policy-violation',
            text: 'too many failed authentication attempts');
        return;
      }
      await _handleSasl2Authenticate(el);
      return;
    }
    if (el.isA('auth', _nsSasl)) {
      if (_authAllowed != null && !_authAllowed()) {
        await _saslFailure('not-authorized');
        await _streamErrorAndClose('policy-violation',
            text: 'too many failed authentication attempts');
        return;
      }
      await _handleSaslAuth(el);
      return;
    }
    if (el.isA('response', _nsSasl)) {
      await _handleSaslResponse(el);
      return;
    }
    if (el.isA('abort', _nsSasl)) {
      await _saslFailure('aborted');
      return;
    }
    await _saslFailure('malformed-request');
  }

  Future<void> _handleRegisterIq(Element iq, Element query) async {
    final id = iq.attrs['id'] ?? '';
    final type = iq.attrs['type'];
    if (type == 'get') {
      final reply = Element('iq', {'type': 'result', 'id': id, 'from': domain});
      final q = reply.c('query', {'xmlns': _nsRegister});
      q.c('instructions').t('Choose a username and password.');
      q.c('username');
      q.c('password');
      await _send(reply);
      return;
    }
    if (type != 'set') {
      await _sendRegisterError(id, 'bad-request', 'modify');
      return;
    }
    final user = query.getChildText('username') ?? '';
    final pass = query.getChildText('password') ?? '';
    if (user.isEmpty || pass.isEmpty) {
      await _sendRegisterError(id, 'not-acceptable', 'modify');
      return;
    }
    if (!userStore.register(user, pass)) {
      await _sendRegisterError(id, 'conflict', 'cancel');
      return;
    }
    final reply = Element('iq', {'type': 'result', 'id': id, 'from': domain});
    await _send(reply);
  }

  Future<void> _sendRegisterError(
    String id,
    String condition,
    String type,
  ) async {
    final iq = Element('iq', {'type': 'error', 'id': id, 'from': domain});
    final err = iq.c('error', {'type': type});
    err.c(condition, {'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas'});
    await _send(iq);
  }

  Future<void> _handleSaslAuth(Element el) async {
    final mech = el.attrs['mechanism'];
    final payload = el.text.trim();
    switch (mech) {
      case 'PLAIN':
        await _handlePlain(payload);
      case 'SCRAM-SHA-1':
        await _handleScramClientFirst(payload, scramSha1Algo);
      case 'SCRAM-SHA-256':
        await _handleScramClientFirst(payload, scramSha256Algo);
      case 'ANONYMOUS':
        await _handleAnonymous();
      default:
        await _saslFailure('invalid-mechanism');
    }
  }

  Future<void> _handleAnonymous() async {
    if (!_allowAnonymous) {
      await _saslFailure('invalid-mechanism');
      return;
    }
    // RFC 4505 §3: server assigns the identity. Generate a 16-hex-char
    // random local-part prefixed `anon-` so it's easy to identify in
    // logs and impossible to collide with a real (XMPP-localpart-valid
    // but human-chosen) account in any reasonable userStore.
    final rng = Random.secure();
    final bytes = List<int>.generate(8, (_) => rng.nextInt(256));
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    await _saslSuccess('anon-$hex');
  }

  Future<void> _handlePlain(String payload) async {
    List<int> raw;
    try {
      raw = base64.decode(payload);
    } catch (_) {
      await _saslFailure('incorrect-encoding');
      return;
    }
    final parts = utf8.decode(raw, allowMalformed: true).split('\u0000');
    if (parts.length != 3) {
      await _saslFailure('malformed-request');
      return;
    }
    final user = parts[1];
    final pass = parts[2];
    if (!await userStore.authenticatePlain(
      user: user,
      password: pass,
      domain: domain,
    )) {
      await _saslFailure('not-authorized');
      return;
    }
    await _saslSuccess(user);
  }

  Future<void> _handleScramClientFirst(
    String payload,
    ScramAlgo algo,
  ) async {
    String clientFirst;
    try {
      clientFirst = utf8.decode(base64.decode(payload));
    } catch (_) {
      await _saslFailure('incorrect-encoding');
      return;
    }
    final rng = Random.secure();
    final nonceBytes = List<int>.generate(18, (_) => rng.nextInt(256));
    final saltBytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final scram = ScramServerExchange(
      algo: algo,
      serverNonce: base64.encode(nonceBytes),
      salt: saltBytes,
      iterationCount: 4096,
      lookupPassword: userStore.lookupPassword,
    );
    String serverFirst;
    try {
      serverFirst = scram.handleClientFirst(clientFirst);
    } on ScramProtoError {
      await _saslFailure('malformed-request');
      return;
    }
    _scram = scram;
    await _send(
      Element('challenge', {'xmlns': _nsSasl})
        ..t(base64.encode(utf8.encode(serverFirst))),
    );
  }

  Future<void> _handleSaslResponse(Element el) async {
    final scram = _scram;
    if (scram == null) {
      await _saslFailure('malformed-request');
      return;
    }
    // After server-final, the client sends an empty <response/> and we
    // reply <success/>. Detect that final empty frame.
    if (scram.username != null && el.text.trim().isEmpty) {
      _scram = null;
      await _saslSuccess(scram.username!);
      return;
    }
    String clientFinal;
    try {
      clientFinal = utf8.decode(base64.decode(el.text.trim()));
    } catch (_) {
      await _saslFailure('incorrect-encoding');
      return;
    }
    String serverFinal;
    try {
      serverFinal = scram.handleClientFinal(clientFinal);
    } on ScramAuthError {
      _scram = null;
      await _saslFailure('not-authorized');
      return;
    } on ScramProtoError {
      _scram = null;
      await _saslFailure('malformed-request');
      return;
    }
    await _send(
      Element('challenge', {'xmlns': _nsSasl})
        ..t(base64.encode(utf8.encode(serverFinal))),
    );
    // Stay in authenticating; the next response (empty) triggers success.
  }

  Future<void> _saslSuccess(String user) async {
    _authedUser = user;
    await _send(Element('success', {'xmlns': _nsSasl}));
    _resetParser();
    _setState(ServerStreamState.awaitingRestartHeader);
  }

  // -- XEP-0388 SASL2 + XEP-0386 Bind 2 + XEP-0484 FAST -------------------

  /// HT-SHA-256-NONE per draft-schmaus-kitten-sasl-ht:
  /// initial-response = `username || 0x00 || HMAC-SHA-256(token, "Initiator")`
  /// (32-byte signature; no channel-binding for the -NONE variant).
  /// On success the server returns `<additional-data>` carrying
  /// `BASE64(HMAC-SHA-256(token, "Responder"))` so the client can verify
  /// mutual authentication.
  Future<void> _handleSasl2Authenticate(Element el) async {
    final mech = el.attrs['mechanism'];
    final irText = el.getChildText('initial-response')?.trim() ?? '';
    Uint8List rawIR;
    try {
      rawIR = irText.isEmpty
          ? Uint8List(0)
          : Uint8List.fromList(base64.decode(irText));
    } catch (_) {
      await _sasl2Failure('incorrect-encoding');
      return;
    }
    String? user;
    String? additionalData;
    switch (mech) {
      case 'PLAIN':
        final payload = utf8.decode(rawIR, allowMalformed: true);
        final parts = payload.split('\u0000');
        if (parts.length != 3) {
          await _sasl2Failure('malformed-request');
          return;
        }
        if (!await userStore.authenticatePlain(
          user: parts[1],
          password: parts[2],
          domain: domain,
        )) {
          await _sasl2Failure('not-authorized');
          return;
        }
        user = parts[1];
      case 'HT-SHA-256-NONE':
        final nul = rawIR.indexOf(0);
        if (nul <= 0 || rawIR.length - nul - 1 != 32) {
          await _sasl2Failure('malformed-request');
          return;
        }
        final candidateUser = utf8.decode(
          rawIR.sublist(0, nul),
          allowMalformed: true,
        );
        final clientSig = rawIR.sublist(nul + 1);
        final token = userStore.lookupFastToken(candidateUser);
        if (token == null) {
          await _sasl2Failure('not-authorized');
          return;
        }
        final tokenBytes = utf8.encode(token);
        final expected = Uint8List.fromList(
          crypto.Hmac(crypto.sha256, tokenBytes)
              .convert(utf8.encode('Initiator'))
              .bytes,
        );
        if (!_constantTimeEquals(clientSig, expected)) {
          await _sasl2Failure('not-authorized');
          return;
        }
        final responder = crypto.Hmac(crypto.sha256, tokenBytes)
            .convert(utf8.encode('Responder'))
            .bytes;
        additionalData = base64.encode(responder);
        user = candidateUser;
      default:
        await _sasl2Failure('invalid-mechanism');
        return;
    }

    _authedUser = user;

    // XEP-0388 §5 user-agent: optional client identification. Recorded
    // on the stream and surfaced via `sasl2-user-agent` so operators can
    // correlate sessions / FAST tokens with a specific device.
    final ua = el.getChild('user-agent');
    if (ua != null) {
      final uaId = ua.attrs['id'];
      if (uaId != null && uaId.isNotEmpty) {
        _userAgentId = uaId;
        events.emit('sasl2-user-agent', {
          'id': uaId,
          'software': ua.getChildText('software'),
          'device': ua.getChildText('device'),
          'user': user,
        });
      }
    }

    // Inline Bind 2: assign resource (from <tag/> hint if present) and
    // transition directly to online — no stream restart, no iq:set bind.
    final bind2 = el.getChild('bind', _nsBind2);
    String resource;
    if (bind2 != null) {
      final tag = bind2.getChildText('tag');
      resource = (tag != null && tag.isNotEmpty)
          ? '$tag.${stanzaId(8)}'
          : stanzaId(8);
    } else {
      resource = stanzaId(8);
    }
    final jid = JID(user, domain, resource);
    _boundJid = jid;

    // Inline FAST token issuance.
    String? issuedToken;
    if (el.getChild('request-token', _nsFast0) != null) {
      issuedToken = userStore.issueFastToken(user);
    }

    // Inline XEP-0198 SM enable: if the client included <enable/> in the
    // SASL2 payload, activate SM now and embed <enabled/> inside the
    // <success/> instead of forcing a separate post-auth round-trip.
    final smInline = el.getChild('enable', _nsSm3);
    Element? smEnabledEl;
    if (smInline != null) {
      _smEnabled = true;
      _smResumable = smInline.attrs['resume'] == 'true';
      _smId = 'sm-${DateTime.now().microsecondsSinceEpoch}';
      smEnabledEl = Element('enabled', {
        'xmlns': _nsSm3,
        'id': _smId!,
        'resume': _smResumable ? 'true' : 'false',
        if (_smResumable) 'max': '600',
      });
    }

    final success = Element('success', {'xmlns': _nsSasl2});
    if (additionalData != null) {
      success.c('additional-data').t(additionalData);
    }
    success.c('authorization-identifier').t(jid.toString());
    if (bind2 != null) {
      success.c('bound', {'xmlns': _nsBind2});
    }
    if (smEnabledEl != null) {
      success.appendChild(smEnabledEl);
    }
    if (issuedToken != null) {
      success.c('token', {
        'xmlns': _nsFast0,
        'token': issuedToken,
        'expiry': DateTime.now()
            .toUtc()
            .add(const Duration(days: 30))
            .toIso8601String(),
      });
    }
    await _send(success);

    _setState(ServerStreamState.online);
    if (smInline != null) {
      _smStartScheduler();
    }
    events.emit('online', jid);
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  Future<void> _sasl2Failure(String condition) async {
    if (condition == 'not-authorized') {
      _recordAuthFailure?.call();
    }
    final f = Element('failure', {'xmlns': _nsSasl2});
    f.c(condition);
    await _send(f);
  }

  Future<void> _handleBind(Element el) async {
    // XEP-0198 §5 resumption: <resume xmlns=sm:3 previd= h=/> replaces
    // <bind/> in the binding phase.
    if (el.isA('resume', _nsSm3)) {
      await _handleResume(el);
      return;
    }
    if (el.name != 'iq' || el.attrs['type'] != 'set') {
      return;
    }
    final id = el.attrs['id'] ?? '';
    final bind = el.getChild('bind', _nsBind);
    if (bind == null) return;
    final requested = bind.getChildText('resource');
    final resource = (requested != null && requested.isNotEmpty)
        ? requested
        : stanzaId(8);
    final jid = JID(_authedUser, domain, resource);
    _boundJid = jid;
    final reply = Element('iq', {'type': 'result', 'id': id});
    reply.c('bind', {'xmlns': _nsBind}).c('jid').t(jid.toString());
    await _send(reply);
    _setState(ServerStreamState.online);
    events.emit('online', jid);
  }

  Future<void> _handleResume(Element el) async {
    final previd = el.attrs['previd'];
    final hStr = el.attrs['h'];
    final user = _authedUser;
    if (previd == null || hStr == null || user == null) {
      await _sendResumeFailure('bad-request');
      return;
    }
    final h = int.tryParse(hStr);
    if (h == null || h < 0 || h >= _smMod) {
      await _sendResumeFailure('bad-request');
      return;
    }
    final old = _resumeLookup?.call(previd, user);
    if (old == null) {
      await _sendResumeFailure('item-not-found');
      return;
    }
    // XEP-0198 §5.2: client's 'h' on <resume/> is how many stanzas it
    // handled from the previous session. Validate via modular distance
    // against the old session's last-acked baseline before adopting.
    final delta = (h - old._smLastAckedH) & 0xFFFFFFFF;
    if (delta > old._smUnacked.length) {
      await _sendResumeFailure('bad-request', includeH: true);
      return;
    }
    // Take over old session state.
    _boundJid = old._boundJid;
    _smInbound = old._smInbound;
    _smOutbound = old._smOutbound;
    _smLastAckedH = h;
    _smId = old._smId;
    _smEnabled = true;
    _smResumable = true;
    carbonsEnabled = old.carbonsEnabled;
    // Prune old unacked queue using the validated modular delta.
    if (delta > 0) old._smUnacked.removeRange(0, delta);
    _smUnacked.addAll(old._smUnacked);
    await _send(
      Element('resumed', {
        'xmlns': _nsSm3,
        'previd': previd,
        'h': '$_smInbound',
      }),
    );
    _setState(ServerStreamState.online);
    // Replay unacked stanzas raw, preserving original seq numbers.
    for (final entry in List.of(_smUnacked)) {
      entry.el.parent = _outRoot;
      await _writeRaw(entry.el.toString());
    }
    _onResumed?.call(old, this);
    events.emit('resumed', _boundJid);
    _smStartScheduler();
  }

  Future<void> _sendResumeFailure(
    String condition, {
    bool includeH = true,
  }) async {
    // XEP-0198 §5.2: <failed/> SHOULD carry h='current_inbound' so the
    // client knows how many of its stanzas we processed.
    final f = Element('failed', {
      'xmlns': _nsSm3,
      if (includeH) 'h': '$_smInbound',
    });
    f.c(condition, {'xmlns': 'urn:ietf:params:xml:ns:xmpp-stanzas'});
    await _send(f);
  }

  void _routeOutbound(Element el) {
    // XEP-0198 nonzas are handled in-stream and never routed.
    if (el.isA('enable', _nsSm3)) {
      _smEnable(el);
      return;
    }
    if (el.isA('r', _nsSm3)) {
      _smRespondAck();
      return;
    }
    if (el.isA('a', _nsSm3)) {
      _smHandleAck(el);
      return;
    }
    // XEP-0352 CSI: client toggles activity.
    if (el.isA('active', _nsCsi)) {
      _csiSetActive(true);
      return;
    }
    if (el.isA('inactive', _nsCsi)) {
      _csiSetActive(false);
      return;
    }
    if (_smEnabled && _isStanza(el)) {
      _smInbound = (_smInbound + 1) & 0xFFFFFFFF;
    }
    final fn = _onStanza;
    final from = _boundJid;
    if (fn != null && from != null) fn(el, from);
  }

  bool _isStanza(Element el) =>
      el.name == 'iq' || el.name == 'message' || el.name == 'presence';

  void _smEnable(Element el) {
    if (_smEnabled || _state != ServerStreamState.online) return;
    _smEnabled = true;
    _smResumable = el.attrs['resume'] == 'true';
    _smId = 'sm-${DateTime.now().microsecondsSinceEpoch}';
    final enabled = Element('enabled', {
      'xmlns': _nsSm3,
      'id': _smId!,
      'resume': _smResumable ? 'true' : 'false',
      if (_smResumable) 'max': '600',
    });
    unawaited(_send(enabled));
    _smStartScheduler();
  }

  void _smRespondAck() {
    if (!_smEnabled) return;
    final a = Element('a', {'xmlns': _nsSm3, 'h': '$_smInbound'});
    unawaited(_send(a));
  }

  void _smHandleAck(Element el) {
    if (!_smEnabled) return;
    final h = int.tryParse(el.attrs['h'] ?? '');
    if (h == null || h < 0 || h >= _smMod) return;
    // XEP-0198 §8: validate the ack via modular distance from the last
    // acked value. If the client claims to have handled more than we
    // have actually sent, close with <handled-count-too-high/>.
    final delta = (h - _smLastAckedH) & 0xFFFFFFFF;
    if (delta > _smUnacked.length) {
      final app = Element('handled-count-too-high', {
        'xmlns': _nsSm3,
        'h': '$h',
        'send-count': '$_smOutbound',
      });
      unawaited(_streamErrorAndClose('undefined-condition', application: app));
      return;
    }
    if (delta > 0) {
      _smUnacked.removeRange(0, delta);
      _smLastAckedH = h;
    }
    _smAckDeadline?.cancel();
    _smAckDeadline = null;
  }

  void _smStartScheduler() {
    if (_smAckRequestInterval <= Duration.zero) return;
    _smPingTimer?.cancel();
    _smPingTimer = Timer.periodic(_smAckRequestInterval, (_) {
      _smSendPing();
    });
  }

  void _smSendPing() {
    if (!_smEnabled ||
        _state == ServerStreamState.closing ||
        _state == ServerStreamState.closed) {
      return;
    }
    unawaited(_send(Element('r', {'xmlns': _nsSm3})));
    // Arm the deadline once; subsequent periodic pings must NOT reset it,
    // otherwise the timeout would slide forever as long as the scheduler
    // keeps ticking. Only the client's <a/> (in _smHandleAck) clears it.
    if (_smAckDeadline != null) return;
    _smAckDeadline = Timer(_smAckTimeout, () {
      if (_state == ServerStreamState.closing ||
          _state == ServerStreamState.closed) {
        return;
      }
      unawaited(_streamErrorAndClose('connection-timeout'));
    });
  }

  void _smStopScheduler() {
    _smPingTimer?.cancel();
    _smPingTimer = null;
    _smAckDeadline?.cancel();
    _smAckDeadline = null;
  }

  // -- outbound API --------------------------------------------------------

  /// Deliver a stanza to this client.
  Future<void> deliver(Element stanza) => _send(stanza);

  Future<void> _send(Element el) async {
    // XEP-0352: while inactive, defer non-essential stanzas. An
    // important stanza flushes the deferred queue first.
    if (!_csiActive && _isStanza(el)) {
      if (_csiDeferrable(el)) {
        _csiCoalesce(el);
        return;
      }
      await _csiFlush();
    }
    if (_smEnabled && _isStanza(el)) {
      _smOutbound = (_smOutbound + 1) & 0xFFFFFFFF;
      _smUnacked.add((seq: _smOutbound, el: el));
    }
    el.parent = _outRoot;
    await _writeRaw(el.toString());
  }

  bool _csiDeferrable(Element el) {
    if (el.name == 'iq') return false;
    if (el.name == 'presence') {
      final t = el.attrs['type'];
      return t == null || t == 'unavailable';
    }
    if (el.name == 'message') {
      if (el.getChild('body') != null) return false;
      if (el.getChild('subject') != null) return false;
      return true;
    }
    return false;
  }

  /// Per XEP-0352 §5.1: coalesce per-contact presence — only the most
  /// recent presence from a given bare-JID needs to be delivered on
  /// flush.
  void _csiCoalesce(Element el) {
    if (el.name == 'presence') {
      final from = el.attrs['from'];
      if (from != null) {
        final bare = from.split('/').first;
        _csiDeferred.removeWhere((q) {
          if (q.name != 'presence') return false;
          final qf = q.attrs['from'];
          return qf != null && qf.split('/').first == bare;
        });
      }
    }
    _csiDeferred.add(el);
  }

  void _csiSetActive(bool active) {
    if (active == _csiActive) return;
    _csiActive = active;
    if (active) unawaited(_csiFlush());
  }

  Future<void> _csiFlush() async {
    if (_csiDeferred.isEmpty) return;
    final pending = List<Element>.of(_csiDeferred);
    _csiDeferred.clear();
    final wasActive = _csiActive;
    _csiActive = true; // prevent re-deferral during replay
    for (final el in pending) {
      await _send(el);
    }
    _csiActive = wasActive;
  }

  Future<void> _sendFeatures(Element features) async {
    features.name = 'stream:features';
    await _send(features);
  }

  Element _authFeatures() {
    final f = Element('stream:features');
    final mechs = f.c('mechanisms', {'xmlns': _nsSasl});
    if (transport.isSecure) {
      mechs.c('mechanism').t('SCRAM-SHA-256');
      mechs.c('mechanism').t('SCRAM-SHA-1');
    }
    mechs.c('mechanism').t('PLAIN');
    if (_allowAnonymous) {
      mechs.c('mechanism').t('ANONYMOUS');
    }
    // SCRAM-SHA-* over SASL2 needs multi-round <challenge>/<response>
    // exchange (XEP-0388 §3); not implemented yet, so SASL2 only offers
    // PLAIN + HT-SHA-256-NONE here. Legacy SASL above carries SCRAM.
    final sasl2 = f.c('authentication', {'xmlns': _nsSasl2});
    sasl2.c('mechanism').t('PLAIN');
    sasl2.c('mechanism').t('HT-SHA-256-NONE');
    final inline = sasl2.c('inline');
    inline.c('bind', {'xmlns': _nsBind2});
    inline.c('sm', {'xmlns': _nsSm3});
    inline.c('fast', {'xmlns': _nsFast0}).c('mechanism').t('HT-SHA-256-NONE');
    if (_inBandRegistration) {
      f.c('register', {'xmlns': _nsRegisterFeature});
    }
    return f;
  }

  Element _startTlsFeatures() {
    final f = Element('stream:features');
    final st = f.c('starttls', {'xmlns': _nsStartTls});
    if (_tlsRequired) st.c('required');
    return f;
  }

  Element _bindFeatures() {
    final f = Element('stream:features');
    f.c('bind', {'xmlns': _nsBind});
    f.c('sm', {'xmlns': _nsSm3});
    f.c('csi', {'xmlns': _nsCsi});
    f.c('ver', {'xmlns': _nsRosterVer});
    return f;
  }

  Future<void> _saslFailure(String condition) async {
    if (condition == 'not-authorized') {
      _recordAuthFailure?.call();
    }
    final f = Element('failure', {'xmlns': _nsSasl});
    f.c(condition);
    await _send(f);
  }

  Future<void> _streamErrorAndClose(
    String condition, {
    String? text,
    String? conditionText,
    Element? application,
  }) async {
    final err = Element('stream:error');
    final cond =
        err.c(condition, {'xmlns': 'urn:ietf:params:xml:ns:xmpp-streams'});
    if (conditionText != null && conditionText.isNotEmpty) {
      cond.t(conditionText);
    }
    if (text != null && text.isNotEmpty) {
      err
          .c('text', {
            'xmlns': 'urn:ietf:params:xml:ns:xmpp-streams',
            'xml:lang': 'en',
          })
          .t(text);
    }
    if (application != null) {
      application.parent = err;
      err.children.add(application);
    }
    await _send(err);
    await close();
  }

  bool _parserErrorReported = false;
  void _onParserError(Object e) {
    // Schedule the stream-error/close BEFORE emitting 'error', because
    // Emitter.emit('error', ...) rethrows when there are no listeners
    // (Node parity).
    if (!_parserErrorReported &&
        _state != ServerStreamState.closed &&
        _state != ServerStreamState.closing) {
      _parserErrorReported = true;
      unawaited(_streamErrorAndClose('not-well-formed'));
    }
    try {
      events.emit('error', e);
    } catch (_) {
      // No 'error' listener: rethrow would mask the stream-error path.
    }
  }

  Future<void> _writeRaw(String s) async {
    await transport.add(utf8.encode(s));
  }

  // -- lifecycle -----------------------------------------------------------

  void _onClientEnd() {
    // Client sent </stream:stream> — if we are awaiting a restart header
    // this is actually a normal protocol moment between restart headers,
    // but the parser still emits onEnd for the prior root. Only treat as
    // shutdown if we were in a steady state.
    if (_state == ServerStreamState.awaitingRestartHeader) return;
    unawaited(close());
  }

  void _onTransportDone() {
    _smStopScheduler();
    if (_smEnabled && _smResumable && _boundJid != null && _smId != null) {
      // Park as resumable instead of tearing down.
      events.emit('resumable', _smId);
      return;
    }
    _setState(ServerStreamState.closed);
    events.emit('end', null);
  }

  /// Graceful close: write footer and tear down.
  Future<void> close() async {
    if (_state == ServerStreamState.closed ||
        _state == ServerStreamState.closing) {
      return;
    }
    _setState(ServerStreamState.closing);
    _smStopScheduler();
    try {
      await _writeRaw('</stream:stream>');
    } catch (_) {
      // ignore
    }
    // Flush any pending writes (so the peer actually receives the
    // closing tag and any preceding `<stream:error>`) and then destroy
    // the socket via transport.close. endOutput alone leaves the read
    // half open, which would prevent onDone (and the 'end' event that
    // drives unavailable-broadcast on session close) from firing.
    try {
      await transport.endOutput();
    } catch (_) {}
    try {
      await transport.close();
    } catch (_) {}
    await _bytesSub.cancel();
    _setState(ServerStreamState.closed);
  }

  /// Send a `<stream:error>` with [condition] (e.g. `system-shutdown`)
  /// and then close the stream. Public counterpart of the internal
  /// `_streamErrorAndClose` used by Server-level shutdown.
  Future<void> closeWithStreamError(
    String condition, {
    String? text,
  }) =>
      _streamErrorAndClose(condition, text: text);
}
