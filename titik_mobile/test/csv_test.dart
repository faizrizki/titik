import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/core/csv.dart';
import 'package:titik_mobile/data/demo_seed.dart';
import 'package:titik_mobile/data/models.dart';

import 'helpers.dart';

void main() {
  group('csvCell', () {
    test('sel biasa tidak diubah, koma/petik/baris baru dikutip', () {
      expect(csvCell('Kopi'), 'Kopi');
      expect(csvCell(12000), '12000');
      expect(csvCell(null), '');
      expect(csvCell('a,b'), '"a,b"');
      expect(csvCell('dia berkata "hai"'), '"dia berkata ""hai"""');
      expect(csvCell('baris1\nbaris2'), '"baris1\nbaris2"');
    });

    test('rumus spreadsheet dinetralkan, angka negatif tetap angka', () {
      expect(csvCell('=HYPERLINK("http://x")'), startsWith('"\'=HYPERLINK'));
      expect(csvCell('+cmd'), "'+cmd");
      expect(csvCell('@SUM(A1)'), "'@SUM(A1)");
      expect(csvCell('-2+3'), "'-2+3");
      expect(csvCell(-5000), '-5000');
    });
  });

  group('transactionsCsv', () {
    test('baris judul + satu baris per transaksi, nilai cocok dengan transaksi',
        () async {
      final r = await Rig.create();
      final h = generateDemoHistory(
        now: r.state.now(),
        products: r.server.catalog,
        branchId: 'b',
        cashierId: 'u',
        cashierName: 'Sari, Lestari', // koma harus dikutip
        approverId: 'a',
        approverName: 'A',
      );
      final csv = transactionsCsv(h.txns);
      final lines = csv.trim().split('\r\n');
      expect(lines.length, h.txns.length + 1);
      expect(lines.first, startsWith('Nomor,Waktu,Kasir,Metode,Status'));
      final t = h.txns.first;
      expect(lines[1], contains(t.id));
      expect(lines[1], contains('"Sari, Lestari"'));
      expect(lines[1], contains(',${t.total},${t.paid},${t.refunded}'));
      // transaksi yang di-void tetap ada di ekspor, dengan statusnya
      expect(csv, contains(',Void,'));
      expect(csv, contains(',Retur,'));
      expect(h.txns.where((t) => t.status == TxnStatus.voided), isNotEmpty);
    });
  });
}
