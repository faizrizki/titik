import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/demo_backend.dart';

void main() {
  test('server demo menerima kasir, manajer, dan owner dengan peran masing-masing', () async {
    final demo = DemoBackend(autoPayAfter: null);
    for (final (email, role) in [
      ('sari@kopisudut.id', 'cashier'),
      ('dimas@kopisudut.id', 'manager'),
      ('OWNER@kopisudut.id', 'owner'),
    ]) {
      final (s, _) = await demo.login(email, 'rahasia123');
      expect(s.role, role, reason: email);
      // Penyetuju void/retur = manajer dan owner saja.
      expect(s.approvers.map((a) => a.id), containsAll(['u-dimas', 'u-owner']));
      expect(s.approvers.length, 2);
    }
  });

  test('email tak dikenal atau kata sandi salah ditolak', () async {
    final demo = DemoBackend(autoPayAfter: null);
    await expectLater(demo.login('x@y.id', 'rahasia123'), throwsA(isA<SyncException>()));
    await expectLater(demo.login('dimas@kopisudut.id', 'salah'), throwsA(isA<SyncException>()));
  });
}
