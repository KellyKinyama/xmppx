// Copyright (C) 2026 xmppx contributors. SPDX-License-Identifier: ISC.
//
// Unit-only tests for the in-memory PushStore. End-to-end push
// behaviour is covered by push_integration_test.dart.

@TestOn('vm')
library;

import 'package:test/test.dart';
import 'package:xmppx_push/xmppx_push.dart';

void main() {
  group('xmppx_push C41 PushStore', () {
    test('put + listFor', () {
      final s = PushStore.inMemory();
      s.put(PushRegistration(
        userBare: 'a@x',
        appServer: 'push.app',
        node: 'n1',
      ));
      expect(s.listFor('a@x').length, 1);
      expect(s.listFor('b@x'), isEmpty);
    });

    test('re-enable for same (appServer,node) replaces', () {
      final s = PushStore.inMemory();
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n'));
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n'));
      expect(s.listFor('a@x').length, 1);
    });

    test('remove with node removes only that one', () {
      final s = PushStore.inMemory();
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n1'));
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n2'));
      s.remove(userBare: 'a@x', appServer: 'p.app', node: 'n1');
      final left = s.listFor('a@x');
      expect(left.length, 1);
      expect(left.single.node, 'n2');
    });

    test('remove without node clears every node on that appServer', () {
      final s = PushStore.inMemory();
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n1'));
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n2'));
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'other.app', node: 'n3'));
      s.remove(userBare: 'a@x', appServer: 'p.app');
      final left = s.listFor('a@x');
      expect(left.length, 1);
      expect(left.single.appServer, 'other.app');
    });

    test('removeAll wipes the user', () {
      final s = PushStore.inMemory();
      s.put(PushRegistration(
          userBare: 'a@x', appServer: 'p.app', node: 'n'));
      s.removeAll('a@x');
      expect(s.listFor('a@x'), isEmpty);
    });
  });
}
