import 'dart:async';
import 'dart:convert';

import 'package:xmppx_events/xmppx_events.dart';
import 'package:xmppx_stream_features/xmppx_stream_features.dart';
import 'package:xmppx_xml/xmppx_xml.dart';

import 'credentials.dart';
import 'entity.dart';
import 'factory.dart';
import 'mechanism.dart';
import 'sasl_error.dart';

/// Callback the host installs to negotiate credentials with the application.
///
/// Mirrors the JS `onAuthenticate(done, mechanisms, allowed, entity)`
/// callback: implementations pick a [mechanism] from the offered list and
/// invoke [done] with credentials. May be async (e.g. prompt the user).
typedef OnAuthenticate =
    Future<void> Function(
      Future<void> Function(SaslCredentials credentials, String mechanism) done,
      List<String> offered,
      SaslEntity entity,
    );

/// Compute the intersection of server-offered mechanism names with those
/// registered on [factory], preserving server order (RFC 6120 lets the
/// server signal preference via `<mechanism>` ordering).
List<String> getAvailableMechanisms(Element mechanisms, SaslFactory factory) {
  final registered = factory.names.toSet();
  final seen = <String>{};
  final out = <String>[];
  for (final m in mechanisms.getChildren('mechanism', nsSasl)) {
    final n = m.text;
    if (registered.contains(n) && seen.add(n)) out.add(n);
  }
  return out;
}

/// Wire SASL into [streamFeatures] for [entity]. When the server offers
/// `<mechanisms>`, [onAuthenticate] is invoked to pick credentials, then the
/// negotiation runs to `<success>` / `<failure>` and the stream is
/// restarted on success.
void installSasl({
  required StreamFeatures streamFeatures,
  required SaslFactory saslFactory,
  required SaslEntity entity,
  required OnAuthenticate onAuthenticate,
}) {
  streamFeatures.use('mechanisms', nsSasl, (ctx, next, feature) async {
    final allowed = getAvailableMechanisms(feature, saslFactory);
    if (allowed.isEmpty) {
      throw SaslError('SASL: No compatible mechanism available.');
    }

    Future<void> done(SaslCredentials creds, String mechName) async {
      final mech = saslFactory.create([mechName]);
      if (mech == null) {
        throw SaslError('SASL: Mechanism $mechName not registered.');
      }
      await _authenticate(
        entity: entity,
        mechanism: mech,
        credentials: _withDefaults(creds, entity.domain),
      );
    }

    await onAuthenticate(done, allowed, entity);
    await entity.restart();
    return null;
  });
}

SaslCredentials _withDefaults(SaslCredentials c, String domain) {
  return SaslCredentials(
    username: c.username,
    password: c.password,
    authzid: c.authzid,
    server: c.server ?? domain,
    host: c.host ?? domain,
    realm: c.realm ?? domain,
    serviceType: c.serviceType,
    serviceName: c.serviceName ?? domain,
  );
}

Future<void> _authenticate({
  required SaslEntity entity,
  required SaslMechanism mechanism,
  required SaslCredentials credentials,
}) async {
  Element? firstFrame;
  if (mechanism.clientFirst) {
    final resp = await mechanism.response(credentials);
    // RFC 6120 §6.4.2: an empty initial response MUST be transmitted as
    // a single '=' character; a missing response means the <auth/> has
    // no text content at all.
    firstFrame = Element('auth', {'xmlns': nsSasl, 'mechanism': mechanism.name});
    if (resp != null) firstFrame.t(resp.isEmpty ? '=' : _b64(resp));
  } else {
    firstFrame = Element('auth', {
      'xmlns': nsSasl,
      'mechanism': mechanism.name,
    });
  }

  await procedure<void>(
    emitter: entity.events,
    sendStanza: firstFrame,
    send: (s) => entity.send(s as Element),
    handler: (raw, done) async {
      final el = raw as Element;
      if (el.getNS() != nsSasl) return;

      switch (el.localName) {
        case 'challenge':
          await mechanism.challenge(_b64dec(el.text));
          final resp = await mechanism.response(credentials);
          final reply = Element('response', {
            'xmlns': nsSasl,
            'mechanism': mechanism.name,
          });
          if (resp != null) reply.t(resp.isEmpty ? '=' : _b64(resp));
          await entity.send(reply);
          return;
        case 'failure':
          throw SaslError.fromElement(el);
        case 'success':
          done();
          return;
      }
    },
  );
}

String _b64(String utf8Plain) => base64.encode(utf8.encode(utf8Plain));
String _b64dec(String s) {
  if (s.isEmpty) return '';
  return utf8.decode(base64.decode(s));
}
