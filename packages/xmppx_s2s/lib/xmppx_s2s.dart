/// Server-to-server federation (XEP-0220 dialback, single-connection MVP).
library;

export 'src/dialback_key.dart' show dialbackKey;
export 'src/s2s_manager.dart' show S2SManager, S2SPeer;
export 'src/srv_resolver.dart'
    show SrvRecord, SrvResolver, UdpSrvResolver;
