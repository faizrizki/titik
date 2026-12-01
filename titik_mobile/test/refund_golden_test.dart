import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/pricing.dart';

/// Angka acuan retur. Sama persis dengan TestPlanReturnParityWithApp di
/// titik_api/internal/domain/domain_test.go: kalau salah satu rumus berubah,
/// kedua tes harus diperbarui bersama (BR-11: server identik dengan aplikasi).
void main() {
  // 2 x 18.000 diskon item 10%, 1 x 15.000, diskon transaksi 1.000, pajak 11%.
  final lines = [
    PriceLine(18000, 2, const Discount.percent(10)),
    PriceLine(15000, 1),
  ];
  final totals =
      computeTotals(lines, txnDiscount: const Discount.amount(1000), taxBps: 1100);

  test('angka acuan retur bertahap (dipakai juga oleh tes Go)', () {
    expect((totals.total, totals.discountTotal, totals.tax), (51504, 4600, 5104));
    var refunded = 0;
    final steps = <int>[];
    for (final q in [
      {0: 1},
      {0: 1, 1: 1},
      {0: 2, 1: 1},
    ]) {
      final amt = refundAmount(
          lines: lines, returnQty: q, orderTotal: totals.total, alreadyRefunded: refunded);
      steps.add(amt);
      refunded += amt;
    }
    // ignore: avoid_print
    print('GOLDEN total=${totals.total} discountTotal=${totals.discountTotal} '
        'tax=${totals.tax} steps=$steps sum=$refunded');
    // Retur A x1, lalu B x1, lalu A x1 (kumulatif).
    expect(steps, [17603, 16298, 17603]);
    expect(refunded, totals.total, reason: 'retur kumulatif tepat sama dengan total');
  });
}
