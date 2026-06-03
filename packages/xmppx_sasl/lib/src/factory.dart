import 'mechanism.dart';

/// Registry of available SASL mechanisms.
///
/// Mirrors npm `saslmechanisms`: register factories under their mechanism
/// name; [create] picks the first registered name that appears in the
/// caller-provided preference list.
class SaslFactory {
  final List<_Entry> _mechs = [];

  /// Register a [factory] under the mechanism [name].
  void register(String name, SaslMechanism Function() factory) {
    _mechs.add(_Entry(name, factory));
  }

  /// Names of registered mechanisms in registration order.
  List<String> get names => [for (final e in _mechs) e.name];

  /// Remove every registration whose [name] equals [mechName]. No-op if
  /// the mechanism isn't registered. Useful when a higher-priority
  /// alternative would be picked otherwise (e.g. testing ANONYMOUS in
  /// isolation by stripping PLAIN/SCRAM first).
  void unregister(String mechName) {
    _mechs.removeWhere((e) => e.name == mechName);
  }

  /// Create the first registered mechanism whose name appears in [allowed].
  SaslMechanism? create(List<String> allowed) {
    for (final e in _mechs) {
      if (allowed.contains(e.name)) return e.factory();
    }
    return null;
  }
}

class _Entry {
  _Entry(this.name, this.factory);
  final String name;
  final SaslMechanism Function() factory;
}
