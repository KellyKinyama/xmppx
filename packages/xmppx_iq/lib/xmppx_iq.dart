/// IQ request/reply helpers.
///
/// * [IqCaller] — send `iq get/set`, await typed reply or [StanzaError].
/// * [IqCallee] — register `get`/`set` handlers by (ns, name).
library;

export 'src/caller.dart';
export 'src/callee.dart';
