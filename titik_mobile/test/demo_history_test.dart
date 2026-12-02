import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:titik_mobile/core/report.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/demo_backend.dart';
import 'package:titik_mobile/data/demo_seed.dart';
import 'package:titik_mobile/data/local_store.dart';
import 'package:titik_mobile/data/models.dart';

DemoHistory _history(DateTime now, DemoBackend demo, {int taxBps = 1100}) => generateDemoHistory(
      now: now,
      products: demo.catalog,
      branchId: 'b-dipatiukur',
      cashierId: 'u-sari',
      cashierName: 'Sari Lestari',
      approverId: 'u-dimas',
      approverName: 'Dimas Prakoso',
      taxBps: taxBps,
    );

void main() {
  final demo = DemoBackend(autoPayAfter: null);
  final now = DateTime(2026, 12, 3, 15, 0);

  test('riwayat contoh konsisten: total, shift, retur, void, dan deterministik', () {
    final h = _history(now, demo);
    expect(h.shifts.length, 7);
    expect(h.txns.length, greaterThan(40));
    expect(h.txns.map((t) => t.id).toSet().length, h.txns.length, reason: 'nomor unik');
    expect(h.txns.every((t) => t.synced), isTrue);
    expect(h.txns.every((t) => !t.time.isAfter(now)), isTrue, reason: 'tidak ada transaksi di masa depan');

    // Ringkasan shift cocok dengan transaksi dan retur pada shift itu.
    for (final sh in h.shifts) {
      final ts = h.txns.where((t) => t.shiftId == sh.uuid);
      expect(sh.cashSales, ts.where((t) => t.method == PayMethod.cash).fold<int>(0, (a, t) => a + t.total));
      expect(sh.qrisSales, ts.where((t) => t.method == PayMethod.qris).fold<int>(0, (a, t) => a + t.total));
      final cashRef = h.refunds
          .where((r) => r.shiftId == sh.uuid && r.method == PayMethod.cash)
          .fold<int>(0, (a, r) => a + r.amount);
      expect(sh.cashRefunds, cashRef);
      expect(sh.expectedCash, sh.openingCash + sh.cashSales - cashRef);
      expect(sh.closingCash! - sh.expectedCash!, sh.difference);
    }
    expect(h.refunds.length, 2);
    expect(h.txns.where((t) => t.status == TxnStatus.voided).length, 1);
    expect(h.txns.where((t) => t.status == TxnStatus.returned).length, 1);
    for (final t in h.txns.where((t) => t.status != TxnStatus.paid)) {
      expect(t.refunded, lessThanOrEqualTo(t.total));
    }
    for (final t in h.txns) {
      expect(t.paid, greaterThanOrEqualTo(t.total));
    }

    // Deterministik: dua kali jalan, hasil sama.
    final h2 = _history(now, demo);
    expect(h2.txns.map((t) => (t.id, t.total)).toList(), h.txns.map((t) => (t.id, t.total)).toList());
  });

  test('ringkasan penjualan dari riwayat contoh berisi angka (hari ini dan 7 hari)', () {
    final h = _history(now, demo);
    final today = startOfDay(now);
    final tomorrow = DateTime(2026, 12, 4);
    final day = buildSalesReport(h.txns, h.refunds, from: today, to: tomorrow);
    final week = buildSalesReport(h.txns, h.refunds,
        from: DateTime(2026, 11, 27), to: tomorrow);
    expect(day.txnCount, greaterThan(0));
    expect(week.txnCount, greaterThan(day.txnCount));
    expect(week.daily.length, 7);
    expect(week.net, week.gross - week.refunds);
    expect(week.topProducts, isNotEmpty);
    expect(week.refunds, h.refunds.fold<int>(0, (a, r) => a + r.amount));
  });

  test('terlalu pagi: hari ini tidak dibuat, tidak ada transaksi di masa depan', () {
    final h = _history(DateTime(2026, 12, 3, 8, 10), demo);
    expect(h.shifts.length, 6);
    expect(h.txns.every((t) => t.time.isBefore(DateTime(2026, 12, 3, 8, 10))), isTrue);
  });

  test('server demo menerima retur atas transaksi contoh', () async {
    final server = DemoBackend(autoPayAfter: null);
    final h = _history(now, server);
    server.registerHistory(h);
    for (final r in h.refunds) {
      expect(server.refunds.containsKey(r.uuid), isTrue);
    }
    expect(server.orders.length, h.txns.length);
  });

  test('AppState.importDemoHistory menyimpan, tidak membuat outbox, dan meneruskan nomor', () async {
    final s = AppState(now: () => now);
    await s.init();
    final h = _history(now, demo);
    await s.importDemoHistory(h);
    expect(s.txns.length, h.txns.length);
    expect(s.pendingSync, 0);
    expect(s.txns.first.time.isAfter(s.txns.last.time), isTrue, reason: 'terbaru di depan');
    expect(s.shifts.length, 7);
    expect(s.refunds.length, 2);
  });

  test('PersistentMemoryStore: data bertahan setelah dibuka ulang, dan wipe menghapusnya', () async {
    SharedPreferences.setMockInitialValues({});
    final a = PersistentMemoryStore();
    await a.open();
    await a.apply([const Op.put(T.orders, 'x', {'id': 'x', 'v': 1})]);
    final b = PersistentMemoryStore(); // simulasi muat ulang halaman
    await b.open();
    expect(await b.readAll(T.orders), [
      {'id': 'x', 'v': 1}
    ]);
    await b.wipe();
    final c = PersistentMemoryStore();
    await c.open();
    expect(await c.readAll(T.orders), isEmpty);
  });

  test('PersistentMemoryStore: data rusak tidak membuat aplikasi gagal buka', () async {
    SharedPreferences.setMockInitialValues({'titik_demo_db_v1': '{bukan json'});
    final s = PersistentMemoryStore();
    await s.open();
    expect(await s.readAll(T.orders), isEmpty);
  });
}
