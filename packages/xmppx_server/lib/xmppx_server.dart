/// Minimal XMPP server: accept TCP, PLAIN auth, resource binding, route.
library;

export 'package:xmppx_connection/xmppx_connection.dart' show Transport;
export 'src/namespaces.dart';
export 'src/roster_store.dart';
export 'src/user_store.dart';
export 'src/ldap_user_store.dart';
export 'src/server_stream.dart';
export 'src/server.dart';
export 'src/offline_store.dart';
export 'src/vcard_store.dart';
export 'src/muc_service.dart';
export 'src/private_xml_store.dart';
export 'src/message_archive.dart';
export 'src/metrics.dart';
export 'src/audit.dart';
export 'src/block_store.dart';
export 'src/entity_caps.dart';
export 'src/pep_store.dart';
export 'src/pending_subscriptions_store.dart';
export 'src/sqlite_stores.dart';
export 'src/xmpp_component.dart';
export 'src/remote_router.dart';
export 'src/cluster_router.dart';
export 'src/shared_roster_store.dart';
export 'src/socks5_proxy.dart';
