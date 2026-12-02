import 'dart:math';

import '../core/pricing.dart';
import 'models.dart';

/// Riwayat penjualan contoh untuk mode demo: 7 hari terakhir, satu shift tertutup per hari,
/// beberapa diskon, satu retur sebagian, dan satu void. Deterministik (angka acak bersemi tetap)
/// sehingga ringkasan penjualan langsung berisi angka yang masuk akal.
class DemoHistory {
  DemoHistory(this.txns, this.shifts, this.refunds);
  final List<Txn> txns; // urut waktu naik
  final List<Shift> shifts;
  final List<Refund> refunds;
}

DemoHistory generateDemoHistory({
  required DateTime now,
  required List<Product> products,
  required String branchId,
  required String cashierId,
  required String cashierName,
  required String approverId,
  required String approverName,
  int taxBps = 0,
  int seed = 7,
}) {
  final rnd = Random(seed);
  final txns = <Txn>[];
  final shifts = <Shift>[];
  final refunds = <Refund>[];
  var seq = 0;
  var uid = 0;
  String uuid(String p) => 'demo-$p-${(++uid).toString().padLeft(4, '0')}';

  final today = DateTime(now.year, now.month, now.day);
  for (var back = 6; back >= 0; back--) {
    final day = DateTime(today.year, today.month, today.day - back);
    final isToday = back == 0;
    final weekend = day.weekday >= 6;
    final open = day.add(const Duration(hours: 8));
    // Hari ini hanya sampai 20 menit sebelum sekarang; lewati bila terlalu pagi.
    final end = isToday ? now.subtract(const Duration(minutes: 20)) : day.add(const Duration(hours: 17));
    if (!end.isAfter(open.add(const Duration(minutes: 30)))) continue;

    final shiftId = uuid('shift');
    final count = isToday ? 4 : (weekend ? 10 + rnd.nextInt(3) : 6 + rnd.nextInt(4));
    final span = end.difference(open).inMinutes;
    final times = List.generate(count, (_) => open.add(Duration(minutes: 10 + rnd.nextInt(span - 10))))
      ..sort();

    var cash = 0, qris = 0, n = 0;
    final dayTxns = <Txn>[];
    for (final t in times) {
      final picked = (List.of(products)..shuffle(rnd)).take(1 + rnd.nextInt(3)).toList();
      final lines = [
        for (final p in picked)
          TxnLine(
            productId: p.id,
            name: p.name,
            sku: p.sku,
            unitPrice: p.price,
            qty: 1 + rnd.nextInt(3),
            discount: rnd.nextInt(10) == 0 ? const Discount.percent(10) : const Discount.none(),
          ),
      ];
      final txnDiscount = rnd.nextInt(14) == 0 ? const Discount.amount(2000) : const Discount.none();
      final totals = computeTotals([for (final l in lines) l.priced],
          txnDiscount: txnDiscount, taxBps: taxBps);
      final method = rnd.nextInt(100) < 35 ? PayMethod.qris : PayMethod.cash;
      final paid = method == PayMethod.cash ? ((totals.total + 4999) ~/ 5000) * 5000 : totals.total;
      final tx = Txn(
        uuid: uuid('order'),
        id: 'TRX-${(++seq).toString().padLeft(4, '0')}',
        time: t,
        method: method,
        lines: lines,
        totals: totals,
        paid: paid,
        txnDiscount: txnDiscount,
        taxBps: taxBps,
        syncState: SyncState.synced,
        shiftId: shiftId,
        cashierName: cashierName,
        branchId: branchId,
        paymentRef: method == PayMethod.qris ? 'DEMO-QRIS-${seq.toString().padLeft(4, '0')}' : null,
      );
      dayTxns.add(tx);
      n++;
      if (method == PayMethod.cash) {
        cash += totals.total;
      } else {
        qris += totals.total;
      }
    }

    // Satu retur sebagian (2 hari lalu) dan satu void (4 hari lalu).
    var cashRefunds = 0;
    void refundOf(Txn tx, {required bool full, required String reason}) {
      final idx = <int, int>{0: full ? tx.lines[0].qty : 1};
      var amount = tx.total;
      final items = <String, int>{};
      if (full) {
        for (final l in tx.lines) {
          items[l.productId] = l.qty;
          tx.returnedQty[l.productId] = l.qty;
        }
        tx.status = TxnStatus.voided;
      } else {
        amount = refundAmount(
          lines: [for (final l in tx.lines) l.priced],
          returnQty: idx,
          orderTotal: tx.total,
        );
        items[tx.lines[0].productId] = 1;
        tx.returnedQty[tx.lines[0].productId] = 1;
        tx.status = TxnStatus.returned;
      }
      tx.refunded = amount;
      final r = Refund(
        uuid: uuid('refund'),
        orderUuid: tx.uuid,
        fullVoid: full,
        items: items,
        reason: reason,
        amount: amount,
        method: tx.method,
        approvedById: approverId,
        approvedByName: approverName,
        requestedBy: cashierName,
        time: tx.time.add(const Duration(minutes: 15)),
        shiftId: shiftId,
      );
      refunds.add(r);
      if (tx.method == PayMethod.cash) cashRefunds += amount;
    }

    if (back == 2) {
      // Retur sebagian 1 unit dari transaksi yang punya minimal 2 item.
      final tx = dayTxns.skip(2).firstWhere((t) => t.itemCount >= 2, orElse: () => dayTxns.last);
      if (tx.itemCount >= 2) refundOf(tx, full: false, reason: 'Salah pesan');
    }
    if (back == 4 && dayTxns.length > 3) {
      refundOf(dayTxns[3], full: true, reason: 'Pelanggan membatalkan pesanan');
    }

    final closeAt = isToday ? null : end;
    final expected = 200000 + cash - cashRefunds;
    shifts.add(Shift(
      uuid: shiftId,
      cashierId: cashierId,
      cashierName: cashierName,
      branchId: branchId,
      openedAt: open,
      openingCash: 200000,
      closedAt: closeAt ?? end,
      closingCash: expected - (back == 3 ? 5000 : 0), // satu hari ada selisih kas
      expectedCash: expected,
      difference: back == 3 ? -5000 : 0,
      salesTotal: cash + qris,
      cashSales: cash,
      qrisSales: qris,
      cashRefunds: cashRefunds,
      txnCount: n - (back == 4 ? 1 : 0),
    ));
    txns.addAll(dayTxns);
  }
  return DemoHistory(txns, shifts, refunds);
}
