import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/pricing.dart';
import 'package:titik_mobile/core/report.dart';
import 'package:titik_mobile/data/models.dart';

Txn _txn(String id, DateTime t, PayMethod m, List<TxnLine> lines,
    {TxnStatus status = TxnStatus.paid, Map<String, int>? returned}) {
  final totals = computeTotals([for (final l in lines) l.priced]);
  return Txn(
    uuid: id,
    id: id,
    time: t,
    method: m,
    lines: lines,
    totals: totals,
    paid: totals.total,
    status: status,
    returnedQty: returned,
  );
}

TxnLine _l(String pid, String name, int price, int qty) =>
    TxnLine(productId: pid, name: name, unitPrice: price, qty: qty);

void main() {
  final d1 = DateTime(2026, 12, 1);
  final d2 = DateTime(2026, 12, 2);
  final d3 = DateTime(2026, 12, 3);

  test('ringkasan: kotor, retur, bersih, metode bayar, terlaris, harian', () {
    final txns = [
      _txn('a', d1.add(const Duration(hours: 9)), PayMethod.cash,
          [_l('p1', 'Kopi', 18000, 2), _l('p2', 'Teh', 12000, 1)]), // 48.000
      _txn('b', d1.add(const Duration(hours: 10)), PayMethod.qris, [_l('p1', 'Kopi', 18000, 1)]), // 18.000
      _txn('c', d2.add(const Duration(hours: 11)), PayMethod.cash, [_l('p2', 'Teh', 12000, 2)],
          returned: {'p2': 1}), // 24.000, 1 teh diretur
      _txn('v', d2.add(const Duration(hours: 12)), PayMethod.cash, [_l('p1', 'Kopi', 18000, 5)],
          status: TxnStatus.voided), // di-void penuh
      _txn('x', d3.add(const Duration(hours: 9)), PayMethod.cash, [_l('p1', 'Kopi', 18000, 1)]), // di luar rentang
    ];
    final refunds = [
      Refund(
          uuid: 'r1',
          orderUuid: 'c',
          fullVoid: false,
          items: const {'p2': 1},
          reason: 'salah',
          amount: 12000,
          method: PayMethod.cash,
          approvedById: 'u',
          approvedByName: 'Dimas',
          requestedBy: 'Sari',
          time: d2.add(const Duration(hours: 13)),
          shiftId: 's'),
      Refund(
          uuid: 'r2',
          orderUuid: 'v',
          fullVoid: true,
          items: const {'p1': 5},
          reason: 'batal',
          amount: 90000,
          method: PayMethod.cash,
          approvedById: 'u',
          approvedByName: 'Dimas',
          requestedBy: 'Sari',
          time: d2.add(const Duration(hours: 12, minutes: 5)),
          shiftId: 's'),
    ];

    final r = buildSalesReport(txns, refunds, from: d1, to: d3);
    expect(r.gross, 48000 + 18000 + 24000 + 90000);
    expect(r.refunds, 102000);
    expect(r.net, 78000);
    expect(r.txnCount, 3, reason: 'transaksi void tidak dihitung');
    expect(r.cashSales, 48000 + 24000 + 90000);
    expect(r.qrisSales, 18000);
    expect(r.average, 26000);
    // Kopi: 2 + 1 = 3; Teh: 1 + (2-1) = 2. Teh hasil retur tidak dihitung terjual.
    expect(r.topProducts.map((p) => (p.name, p.qty)), [('Kopi', 3), ('Teh', 2)]);
    expect(r.itemsSold, 5);
    expect(r.topProducts[1].revenue, 24000 + 12000 - 12000, reason: '1 teh pada txn a + 1 sisa pada c');

    expect(r.daily.map((d) => d.day), [d1, d2]);
    expect(r.daily.map((d) => d.net), [66000, 24000 + 90000 - 12000 - 90000]);
  });

  test('rentang tanpa transaksi tetap memuat hari kosong', () {
    final r = buildSalesReport(const [], const [], from: d1, to: DateTime(2026, 12, 4));
    expect((r.gross, r.net, r.txnCount, r.average), (0, 0, 0, 0));
    expect(r.daily.length, 3);
    expect(r.topProducts, isEmpty);
  });
}
