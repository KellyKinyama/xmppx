import 'dart:async';

import 'package:xmppx_jid/xmppx_jid.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'compose.dart';
import 'context.dart';

/// Sink for stanzas leaving an entity. Returning a Future lets the caller
/// wait for the bytes to flush.
typedef Sender = Future<void> Function(Element stanza);

/// Reports a middleware that threw — typically logged or emitted by the
/// owning entity.
typedef ErrorSink = void Function(Object error, StackTrace stack);

/// Two-direction middleware orchestrator.
///
/// - [use]    registers an *incoming* handler. The first non-null reply
///            short-circuits the chain and is sent automatically.
/// - [filter] registers an *outgoing* handler. Each filter may mutate or
///            replace the stanza on its way out.
class Middleware {
  Middleware({
    required Sender send,
    required ErrorSink onError,
    this.ourJid,
    this.ourDomain,
  }) : _send = send,
       _onError = onError;

  final Sender _send;
  final ErrorSink _onError;
  JID? ourJid;
  String? ourDomain;

  final List<MiddlewareFn> _incoming = [];
  final List<MiddlewareFn> _outgoing = [];

  MiddlewareFn use(MiddlewareFn fn) {
    _incoming.add(fn);
    return fn;
  }

  MiddlewareFn filter(MiddlewareFn fn) {
    _outgoing.add(fn);
    return fn;
  }

  /// Run a received stanza through the incoming chain; auto-send any reply.
  Future<void> handleIncoming(Element stanza) async {
    final ctx = IncomingContext(stanza, ourJid: ourJid, ourDomain: ourDomain);
    try {
      final reply = await compose(_incoming)(ctx, _noop);
      if (reply != null) await _send(reply);
    } catch (e, st) {
      _onError(e, st);
    }
  }

  /// Run a stanza we are about to emit through the outgoing chain; if no
  /// filter replaces it the original is sent.
  Future<void> handleOutgoing(Element stanza) async {
    final ctx = OutgoingContext(stanza, ourJid: ourJid, ourDomain: ourDomain);
    try {
      final replaced = await compose(_outgoing)(ctx, _noop);
      await _send(replaced ?? stanza);
    } catch (e, st) {
      _onError(e, st);
    }
  }

  static Future<Element?> _noop() async => null;
}
