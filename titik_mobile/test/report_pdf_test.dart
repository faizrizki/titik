import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/report.dart';
import 'package:titik_mobile/core/report_pdf.dart';

void main() {
  SalesReport report({int days = 1, bool empty = false}) {
    final from = DateTime(2026, 12, 5).subtract(Duration(days: days - 1));
    return SalesReport(
      from: from,
      to: DateTime(2026, 12, 6),
      gross: empty ? 0 : 150000,
      refunds: empty ? 0 : 12000,
      txnCount: empty ? 0 : 7,
      cashSales: empty ? 0 : 100000,
      qrisSales: empty ? 0 : 50000,
      itemsSold: empty ? 0 : 20,
      topProducts: empty ? [] : [const ProductSales('p1', 'Kopi Susu', 9, 135000)],
      daily: [
        for (var i = 0; i < days; i++)
          DaySales(from.add(Duration(days: i)), empty ? 0 : 1000 * (i + 1), empty ? 0 : 1)
      ],
    );
  }

  Future<List<int>> build(SalesReport r) => buildReportPdf(r,
      business: 'Kopi Sudut',
      branch: 'Dipatiukur',
      preparedBy: 'Dimas',
      generatedAt: DateTime(2026, 12, 5, 9, 30));

  test('menghasilkan berkas PDF yang sah untuk satu hari dan tujuh hari', () async {
    for (final r in [report(), report(days: 7)]) {
      final b = await build(r);
      expect(latin1.decode(b.sublist(0, 5)), '%PDF-');
      expect(b.length, greaterThan(1000));
    }
  });

  test('laporan kosong tetap bisa dibuat', () async {
    final b = await build(report(empty: true));
    expect(latin1.decode(b.sublist(0, 5)), '%PDF-');
  });

  test('nilai negatif dan karakter non-Latin tidak merusak PDF', () async {
    final r = SalesReport(
      from: DateTime(2026, 12, 5),
      to: DateTime(2026, 12, 6),
      gross: 0,
      refunds: 5000,
      txnCount: 0,
      cashSales: 0,
      qrisSales: 0,
      itemsSold: 1,
      topProducts: [const ProductSales('p', 'Teh ☕ 茶', 1, 5000)],
      daily: [DaySales(DateTime(2026, 12, 5), -5000, 0)],
    );
    final b = await build(r);
    expect(latin1.decode(b.sublist(0, 5)), '%PDF-');
  });
}
