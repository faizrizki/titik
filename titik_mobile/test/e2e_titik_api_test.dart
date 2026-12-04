// Uji ujung-ke-ujung melawan titik_api sungguhan.
// Jalankan: flutter test test/e2e_titik_api_test.dart --dart-define=E2E_API=http://localhost:8080
@Tags(['e2e'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/pricing.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/local_store.dart';
import 'package:titik_mobile/data/models.dart';
import 'package:titik_mobile/data/sync_service.dart';
import 'package:titik_mobile/data/titik_api_backend.dart';

const _url = String.fromEnvironment('E2E_API');

void main() {
  test('login -> pull katalog -> shift -> jual -> push -> server menerima', () async {
    HttpOverrides.global = null; // flutter_test memblokir HTTP secara bawaan
    final tokens = MemoryTokenStore();
    final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
    final state = AppState(store: MemoryStore(), tokens: tokens)..auth = api;
    await state.init();
    final sync = SyncService(
        state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
    state.sync = sync;

    await state.login('sari@kopisudut.id', 'rahasia123');
    expect(state.loggedIn, isTrue);
    expect(state.session!.businessName, 'Kopi Sudut');
    expect(state.session!.branchName, 'Sudut Dipatiukur');

    await sync.syncNow(force: true);
    expect(sync.lastError, isNull);
    expect(state.products, isNotEmpty, reason: 'katalog turun dari server');
    final p = state.products.first;
    final stockBefore = state.stock[p.id] ?? 0;
    // ignore: avoid_print
    print('katalog=${state.products.length} produk=${p.name} harga=${p.price} stok=$stockBefore');

    await state.openShift(100000);
    state.add(p.id, 2);
    final t = await state.checkout(PayMethod.cash, state.total + 5000);
    await state.closeShift(100000 + t.total);

    await sync.syncNow(force: true);
    expect(sync.lastError, isNull);
    expect(state.outbox, isEmpty, reason: 'semua operasi terkirim');
    expect(state.txnByUuid(t.uuid)!.synced, isTrue);

    // Server sungguh menyimpan transaksi dan mengurangi stok.
    final tok = (await tokens.read())!.access;
    final c = HttpClient();
    Future<Map> get(String path) async {
      final rq = await c.getUrl(Uri.parse('$_url$path'));
      rq.headers.set('authorization', 'Bearer $tok');
      final rs = await rq.close();
      return jsonDecode(await utf8.decodeStream(rs)) as Map;
    }

    final tx = await get('/v1/transactions/${t.uuid}');
    expect(tx['status'], 'paid');
    expect((tx['lines'] as List).single['qty'], 2);
    final lv = (await get('/v1/stock'))['levels'] as Map;
    expect(lv[p.id], stockBefore - 2);
    c.close();

    // Kirim ulang aman (idempoten): tidak ada duplikasi.
    final res = await api.push(OutboxItem(
        seq: 99, id: t.uuid, type: 'order', payload: t.toApiJson(), createdAt: 0));
    expect(res.duplicate, isTrue);
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('retur online: PIN salah ditolak, PIN benar disetujui server, stok kembali', () async {
    HttpOverrides.global = null;
    final tokens = MemoryTokenStore();
    final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
    final state = AppState(store: MemoryStore(), tokens: tokens)
      ..auth = api
      ..returns = api;
    await state.init();
    final sync = SyncService(
        state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
    state.sync = sync;
    await state.login('sari@kopisudut.id', 'rahasia123');
    await sync.syncNow(force: true);

    final p = state.products.first;
    await state.openShift(100000);
    state.add(p.id, 2);
    final t = await state.checkout(PayMethod.cash, state.total);

    ReturnRequest req(bool v, {int qty = 1}) => ReturnRequest(
        txnId: t.id, fullVoid: v, items: {p.id: qty}, reason: 'Salah pesan', amount: p.price);

    // Belum tersinkron: ditolak sebelum menyentuh server.
    await expectLater(state.applyReturnOnline(req(false), '1234'),
        throwsA(isA<BusinessRuleException>()));

    await sync.syncNow(force: true);
    final before = state.stock[p.id]!;

    await expectLater(
        state.applyReturnOnline(req(false), '0000'), throwsA(isA<BadPinException>()));
    expect(state.txnByUuid(t.uuid)!.refunded, 0, reason: 'PIN salah tidak mengubah apa pun');

    // Retur 1 dari 2 unit = setengah total (termasuk pajak bila ada), dihitung server.
    final preview = state.refundValue(state.txnByUuid(t.uuid)!, {p.id: 1});
    final r = await state.applyReturnOnline(req(false), '1234');
    expect(r.amount, preview, reason: 'nilai dari server = pratinjau aplikasi');
    expect(r.amount, t.total ~/ 2);
    expect(state.txnByUuid(t.uuid)!.refunded, r.amount);
    expect(state.stock[p.id], before + 1);
    expect(state.outbox.where((o) => o.type == 'refund'), isEmpty, reason: 'tidak lewat outbox');

    final tok = (await tokens.read())!.access;
    final c = HttpClient();
    final rq = await c.getUrl(Uri.parse('$_url/v1/transactions/${t.uuid}'));
    rq.headers.set('authorization', 'Bearer $tok');
    final tx = jsonDecode(await utf8.decodeStream(await rq.close())) as Map;
    c.close();
    expect(tx['refunded'], r.amount);
    expect(tx['status'], 'returned');
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('access token kedaluwarsa: diperbarui otomatis lewat refresh token; logout mencabutnya', () async {
    HttpOverrides.global = null;
    final tokens = MemoryTokenStore();
    final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
    final (_, t) = await api.login('sari@kopisudut.id', 'rahasia123');
    expect(t.refresh, isNotEmpty);
    await tokens.write(AuthTokens('token-basi', t.refresh));

    final page = await api.changes(SyncKind.product, null); // 401 -> refresh -> ulang
    expect(page.items, isNotEmpty);
    final n = (await tokens.read())!;
    expect(n.access, isNot('token-basi'));
    expect(n.refresh, isNot(t.refresh), reason: 'refresh token dirotasi');

    await api.logout(n.refresh);
    await tokens.write(AuthTokens('token-basi', n.refresh));
    await expectLater(api.changes(SyncKind.product, null),
        throwsA(isA<SyncException>().having((e) => e.authExpired, 'authExpired', true)));
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('retur dengan diskon item + diskon transaksi + pajak: pratinjau aplikasi = nilai server',
      () async {
    HttpOverrides.global = null;
    final tokens = MemoryTokenStore();
    final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
    final state = AppState(store: MemoryStore(), tokens: tokens)
      ..auth = api
      ..returns = api;
    await state.init();
    final sync = SyncService(
        state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
    state.sync = sync;
    await state.login('sari@kopisudut.id', 'rahasia123');
    await sync.syncNow(force: true);

    final ps = state.products;
    final a = ps[0], b = ps[1];
    await state.openShift(100000);
    state.add(a.id, 2);
    state.add(b.id, 1);
    state.setLineDiscount(a.id, const Discount.percent(10));
    state.setTxnDiscount(const Discount.amount(1000));
    final t = await state.checkout(PayMethod.cash, state.total + 10000);
    await sync.syncNow(force: true);
    expect(state.txnByUuid(t.uuid)!.synced, isTrue, reason: 'server menerima diskon item dan pajak');
    // ignore: avoid_print
    print('pajak=${state.taxBps}bps total=${t.total} diskon=${t.discount} tax=${t.tax}');

    var refunded = 0;
    for (final pid in [a.id, b.id, a.id]) {
      final req = ReturnRequest(
          txnId: t.id, fullVoid: false, items: {pid: 1}, reason: 'uji', amount: 0);
      final preview = state.refundValue(state.txnByUuid(t.uuid)!, {pid: 1});
      final r = await state.applyReturnOnline(req, '1234');
      expect(r.amount, preview, reason: 'angka di layar pengajuan sama dengan yang dikembalikan');
      refunded += r.amount;
    }
    expect(refunded, t.total, reason: 'retur kumulatif tepat sama dengan total');
    expect(state.txnByUuid(t.uuid)!.refunded, t.total);
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('kelola katalog: manajer membuat, mengubah, menonaktifkan; kasir ditolak', () async {
    HttpOverrides.global = null;
    Future<(AppState, TitikApiBackend, SyncService)> device(String email) async {
      final tokens = MemoryTokenStore();
      final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
      final state = AppState(store: MemoryStore(), tokens: tokens)
        ..auth = api
        ..catalogAdmin = api;
      await state.init();
      final sync = SyncService(
          state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
      state.sync = sync;
      await state.login(email, 'rahasia123');
      await sync.syncNow(force: true);
      return (state, api, sync);
    }

    final (mgr, _, _) = await device('dimas@kopisudut.id');
    final (cashier, _, cashierSync) = await device('sari@kopisudut.id');

    final sku = 'E2E-${DateTime.now().millisecondsSinceEpoch}';
    final p = await mgr.createProduct(
        sku: sku, name: 'Produk e2e', categoryId: '', categoryName: 'Kopi', price: 9000,
        initialStock: 4);
    await cashierSync.syncNow(force: true);
    expect(cashier.maybeProduct(p.id)?.price, 9000);
    expect(cashier.stock[p.id], 4);

    await mgr.updateProduct(p.id, name: 'Produk e2e 2', categoryId: '', categoryName: 'Kopi', price: 9500);
    await cashierSync.syncNow(force: true);
    expect(cashier.maybeProduct(p.id)?.name, 'Produk e2e 2');
    expect(cashier.maybeProduct(p.id)?.price, 9500);

    await expectLater(
        mgr.createProduct(sku: sku, name: 'Kembar', categoryId: '', categoryName: '', price: 1),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 409)));

    await mgr.deactivateProduct(p.id);
    await cashierSync.syncNow(force: true);
    expect(cashier.maybeProduct(p.id), isNull);

    // Kasir ditolak oleh aplikasi (dan server akan menolak dengan 403 bila dipaksa).
    await expectLater(
        cashier.createProduct(sku: 'Z', name: 'Z', categoryId: '', price: 1),
        throwsA(isA<BusinessRuleException>()));
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('dasbor manajer membaca transaksi dan retur kasir dari perangkat lain', () async {
    HttpOverrides.global = null;
    Future<(AppState, SyncService)> device(String email) async {
      final tokens = MemoryTokenStore();
      final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
      final state = AppState(store: MemoryStore(), tokens: tokens)
        ..auth = api
        ..returns = api;
      await state.init();
      final sync = SyncService(
          state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
      state.sync = sync;
      await state.login(email, 'rahasia123');
      await sync.syncNow(force: true);
      return (state, sync);
    }

    final (cashier, cashierSync) = await device('sari@kopisudut.id');
    final (mgr, mgrSync) = await device('dimas@kopisudut.id');
    expect(cashier.canReadAllSales, isFalse);

    final p = cashier.products.first;
    await cashier.openShift(100000);
    cashier.add(p.id, 2);
    final t = await cashier.checkout(PayMethod.cash, cashier.total);
    await cashierSync.syncNow(force: true);
    expect(cashier.txnByUuid(t.uuid)!.synced, isTrue);

    await mgrSync.syncNow(force: true);
    final seen = mgr.txnByUuid(t.uuid);
    expect(seen, isNotNull, reason: 'manajer melihat penjualan kasir');
    expect(seen!.total, t.total);
    expect(seen.cashierName, isNotEmpty);
    expect(seen.lines.single.name, p.name);

    final r = await cashier.applyReturnOnline(
        ReturnRequest(txnId: t.id, fullVoid: false, items: {p.id: 1}, reason: 'uji', amount: 0),
        '1234');
    await mgrSync.syncNow(force: true);
    expect(mgr.txnByUuid(t.uuid)!.refunded, r.amount);
    expect(mgr.refunds.where((x) => x.orderUuid == t.uuid), hasLength(1));
    await mgrSync.syncNow(force: true); // idempoten
    expect(mgr.refunds.where((x) => x.orderUuid == t.uuid), hasLength(1));
    expect(cashier.cursors.containsKey(SyncKind.txn), isFalse, reason: 'kasir tidak menarik');
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('penyesuaian stok: manajer mengoreksi, kasir melihat hasilnya, riwayat tercatat', () async {
    HttpOverrides.global = null;
    Future<(AppState, SyncService)> device(String email) async {
      final tokens = MemoryTokenStore();
      final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
      final state = AppState(store: MemoryStore(), tokens: tokens)
        ..auth = api
        ..catalogAdmin = api;
      await state.init();
      final sync = SyncService(
          state: state, api: api, probe: ManualConnectivity(true), periodic: const Duration(days: 1));
      state.sync = sync;
      await state.login(email, 'rahasia123');
      await sync.syncNow(force: true);
      return (state, sync);
    }

    final (mgr, _) = await device('dimas@kopisudut.id');
    final (cashier, cashierSync) = await device('sari@kopisudut.id');
    final p = mgr.products.first;
    final before = mgr.stock[p.id]!;

    final bal = await mgr.adjustStock(p.id, 6, 'Restock e2e');
    expect(bal, before + 6);
    await cashierSync.syncNow(force: true);
    expect(cashier.stock[p.id], before + 6);

    final h = await mgr.stockMovements(productId: p.id, limit: 5);
    expect(h.first.reason, 'adjustment');
    expect((h.first.delta, h.first.note, h.first.by), (6, 'Restock e2e', 'Dimas Prakoso'));

    final log = await mgr.auditLog(limit: 5);
    expect(log.first.action, 'stock.adjust');
    expect(log.first.actor, 'Dimas Prakoso');
    expect(log.first.detail, startsWith('+6 · Restock e2e'));
    await expectLater(cashier.auditLog(), throwsA(isA<BusinessRuleException>()));

    await expectLater(mgr.adjustStock(p.id, -(bal + 1), 'terlalu banyak'),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 422)));
    await expectLater(
        cashier.adjustStock(p.id, 1, 'x'), throwsA(isA<BusinessRuleException>()));
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);

  test('tim: owner menambah kasir, kasir wajib ganti sandi, owner menonaktifkan dan akses putus seketika', () async {
    HttpOverrides.global = null;
    Future<(AppState, TitikApiBackend, MemoryTokenStore)> device(String email, String pw) async {
      final tokens = MemoryTokenStore();
      final api = TitikApiBackend(baseUrl: _url, tokens: tokens);
      final state = AppState(store: MemoryStore(), tokens: tokens)
        ..auth = api
        ..catalogAdmin = api
        ..team = api
        ..account = api;
      await state.init();
      await state.login(email, pw);
      return (state, api, tokens);
    }

    final (owner, _, _) = await device('owner@kopisudut.id', 'rahasia123');
    final (mgr, _, _) = await device('dimas@kopisudut.id', 'rahasia123');

    // manajer boleh melihat tetapi tidak mengubah
    expect((await mgr.listTeam()).length, greaterThanOrEqualTo(3));
    await expectLater(
        mgr.createMember(name: 'X', email: 'x@y.id', role: 'cashier', password: 'sementara1'),
        throwsA(isA<BusinessRuleException>()));

    final email = 'e2e-${DateTime.now().microsecondsSinceEpoch}@kopisudut.id';
    final m = await owner.createMember(
        name: 'Budi E2E', email: email, role: 'cashier', password: 'sementara1');
    expect((m.active, m.mustChangePassword, m.role), (true, true, 'cashier'));
    await expectLater(
        owner.createMember(name: 'Dup', email: email.toUpperCase(), role: 'cashier', password: 'sementara1'),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 409)));

    final (budi, budiApi, budiTokens) = await device(email, 'sementara1');
    expect(budi.mustChangePassword, isTrue);
    final oldRefresh = (await budiTokens.read())!.refresh;

    await expectLater(budi.changePassword('salah-salah', 'baruBARU99'),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 403)));
    await budi.changePassword('sementara1', 'baruBARU99');
    expect(budi.mustChangePassword, isFalse);
    expect((await budiTokens.read())!.refresh, isNot(oldRefresh));
    // token baru dari server langsung bisa dipakai
    await budiApi.changes(SyncKind.product, null);
    await expectLater(budiApi.refresh(oldRefresh), throwsA(isA<SyncException>()));
    await device(email, 'baruBARU99'); // masuk dengan sandi baru

    // kasir tidak boleh melihat tim
    await expectLater(budi.listTeam(), throwsA(isA<BusinessRuleException>()));

    // nonaktifkan: token yang masih berlaku langsung ditolak, masuk ulang gagal
    await owner.updateMember(m.id, active: false);
    await expectLater(budiApi.changes(SyncKind.product, null),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 401)));
    await expectLater(device(email, 'baruBARU99'),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 401)));

    // akun sendiri dan owner terakhir dilindungi di server
    final me = (await owner.listTeam()).firstWhere((x) => x.email == 'owner@kopisudut.id');
    await expectLater(owner.updateMember(me.id, active: false),
        throwsA(isA<SyncException>().having((e) => e.status, 'status', 422)));

    final log = (await owner.auditLog(limit: 20)).where((r) => r.isTeam).map((r) => r.title).toList();
    expect(log.take(2), ['Akun dinonaktifkan', 'Anggota ditambahkan']);
  }, skip: _url.isEmpty ? 'set --dart-define=E2E_API' : false);
}
