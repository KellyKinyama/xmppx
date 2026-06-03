import 'dart:convert';

import 'package:crypto/crypto.dart';

/// XEP-0115 §5: an identity (category / type / optional xml:lang / name)
/// contributing to an entity-caps verification hash.
class CapsIdentity {
  CapsIdentity({
    required this.category,
    required this.type,
    this.xmlLang,
    this.name,
  });

  final String category;
  final String type;
  final String? xmlLang;
  final String? name;
}

/// XEP-0115 §5.4: a XEP-0128 data form contributing to a verification
/// hash. [formType] is the value of the form's `FORM_TYPE` field; the
/// `FORM_TYPE` field itself MUST NOT appear in [fields].
class CapsForm {
  CapsForm({required this.formType, Map<String, List<String>>? fields})
    : fields = fields ?? const {};

  final String formType;
  final Map<String, List<String>> fields;
}

/// Compute the XEP-0115 verification hash from the given disco identities,
/// feature vars, and XEP-0128 extended forms.
///
/// Returns the algorithm-prefixed digest as `(hash, ver)` so callers can
/// stamp `<c xmlns='http://jabber.org/protocol/caps' hash='sha-1'
/// node='...' ver='...'/>`. Only `sha-1` is implemented (matches the
/// example vectors in XEP-0115 §5.2 / §5.3).
({String hash, String ver}) entityCapsHash({
  required List<CapsIdentity> identities,
  required List<String> features,
  List<CapsForm> forms = const [],
}) {
  final s = StringBuffer();

  final sortedIdents = [...identities]..sort((a, b) {
    final c = a.category.compareTo(b.category);
    if (c != 0) return c;
    final t = a.type.compareTo(b.type);
    if (t != 0) return t;
    final l = (a.xmlLang ?? '').compareTo(b.xmlLang ?? '');
    if (l != 0) return l;
    return (a.name ?? '').compareTo(b.name ?? '');
  });
  for (final id in sortedIdents) {
    s
      ..write(id.category)
      ..write('/')
      ..write(id.type)
      ..write('/')
      ..write(id.xmlLang ?? '')
      ..write('/')
      ..write(id.name ?? '')
      ..write('<');
  }

  final sortedFeatures = [...features]..sort();
  for (final f in sortedFeatures) {
    s
      ..write(f)
      ..write('<');
  }

  final sortedForms = [...forms]..sort((a, b) => a.formType.compareTo(b.formType));
  for (final form in sortedForms) {
    s
      ..write(form.formType)
      ..write('<');
    final keys = form.fields.keys.toList()..sort();
    for (final k in keys) {
      s
        ..write(k)
        ..write('<');
      final values = [...?form.fields[k]]..sort();
      for (final v in values) {
        s
          ..write(v)
          ..write('<');
      }
    }
  }

  final digest = sha1.convert(utf8.encode(s.toString())).bytes;
  return (hash: 'sha-1', ver: base64.encode(digest));
}
