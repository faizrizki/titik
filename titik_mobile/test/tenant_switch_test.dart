import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/models.dart';

import 'helpers.dart';

/// Server palsu: login mengembalikan tenant tertentu.
class _OtherTenant implements AuthApi {
  _OtherTenant(this.tenantId);
  final String tenantId;
  @override
  Future<(Session, AuthTokens)> login(String email, String password) async => (
        Session(
            userId: 'u',
            name: 'Sari',
            role: 'cashier',
            tenantId: tenantId,
            businessName: 'Usaha',
            branchId: 'b',
            branchName: 'Cabang'),
        const AuthTokens('a', 'r')
      );
  @override
  Future<AuthTokens> refresh(String t) => throw UnimplementedError();
  @override
  Future<void> logout(String t) async {}
}

void main() {
  /// Perangkat dengan data tenant demo, lalu dibuka ulang tanpa token
  /// (penyimpanan aman tak terbaca / pemasangan ulang): sesi null, data tetap.
  Future<AppState> reopenWithoutTokens(Rig r) async {
    final s = AppState(store: r.store, tokens: MemoryTokenStore(), now: r.clock.now);
    await s.init();
    return s;
  }

  test('sesi hilang tetapi data lokal tenant lain ada: login ke tenant baru membersihkannya',
      () async {
    final r = await Rig.create();
    expect(r.state.products, isNotEmpty);
    final s = await reopenWithoutTokens(r);
    expect(s.loggedIn, isFalse);
    expect(s.products, isNotEmpty, reason: 'data lama masih ada sebelum login');

    s.auth = _OtherTenant('tenant-baru');
    await s.login('x@y.z', 'pw');

    expect(s.products, isEmpty, reason: 'katalog tenant lama tidak boleh bercampur');
    expect(s.cursors, isEmpty, reason: 'kursor sinkron lama tidak boleh dipakai');
    expect(s.txns, isEmpty);
    expect(s.session!.tenantId, 'tenant-baru');
  });

  test('tenant sama setelah sesi hilang: data dan antrean dipertahankan', () async {
    final r = await Rig.create(online: false);
    await r.openShift();
    await r.sell(r.state.products.first.id); // belum terkirim
    final pending = r.state.outbox.length;
    expect(pending, greaterThan(0));

    final s = await reopenWithoutTokens(r);
    s.auth = _OtherTenant(r.state.session!.tenantId);
    await s.login('x@y.z', 'pw');

    expect(s.outbox.length, pending, reason: 'antrean kasir yang sama tidak hilang');
    expect(s.products, isNotEmpty);
  });

  test('tenant berbeda saat masih ada antrean: login ditolak, data aman', () async {
    final r = await Rig.create(online: false);
    await r.openShift();
    await r.sell(r.state.products.first.id);
    final s = await reopenWithoutTokens(r);
    s.auth = _OtherTenant('tenant-lain');
    await expectLater(s.login('x@y.z', 'pw'), throwsA(isA<BusinessRuleException>()));
    expect(s.outbox, isNotEmpty);
    expect(s.loggedIn, isFalse);
  });

  test('keluar lalu login tenant lain: data tenant sebelumnya dibersihkan', () async {
    final r = await Rig.create();
    await r.sync.syncNow(force: true);
    await r.state.logout();
    expect(r.state.products, isNotEmpty);
    r.state.auth = _OtherTenant('tenant-lain');
    await r.state.login('x@y.z', 'pw');
    expect(r.state.products, isEmpty);
  });
}
