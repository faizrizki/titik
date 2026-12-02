import '../data/models.dart';

/// Ringkasan penjualan satu rentang waktu, dihitung dari data lokal (tanpa server).
///
/// Aturan hitung (cukup sederhana agar bisa dijelaskan ke pemilik usaha):
/// - Penjualan kotor = jumlah `total` semua transaksi dalam rentang (termasuk yang kemudian di-void).
/// - Pengembalian = jumlah nilai void/retur yang dicatat dalam rentang (berdasar waktu retur).
/// - Penjualan bersih = kotor - pengembalian.
/// - Jumlah transaksi tidak menghitung transaksi yang di-void penuh.
class SalesReport {
  const SalesReport({
    required this.from,
    required this.to,
    required this.gross,
    required this.refunds,
    required this.txnCount,
    required this.cashSales,
    required this.qrisSales,
    required this.itemsSold,
    required this.topProducts,
    required this.daily,
  });

  final DateTime from; // inklusif
  final DateTime to; // eksklusif
  final int gross;
  final int refunds;
  final int txnCount;
  final int cashSales;
  final int qrisSales;
  final int itemsSold;
  final List<ProductSales> topProducts;
  final List<DaySales> daily;

  int get net => gross - refunds;
  int get average => txnCount == 0 ? 0 : (net / txnCount).round();
}

class ProductSales {
  const ProductSales(this.productId, this.name, this.qty, this.revenue);
  final String productId;
  final String name;
  final int qty; // setelah dikurangi retur
  final int revenue; // nilai item setelah diskon item, dikurangi bagian yang diretur
}

class DaySales {
  const DaySales(this.day, this.net, this.txnCount);
  final DateTime day; // 00:00 lokal
  final int net;
  final int txnCount;
}

DateTime startOfDay(DateTime d) => DateTime(d.year, d.month, d.day);

/// [from] inklusif, [to] eksklusif. [topN] membatasi daftar produk terlaris.
SalesReport buildSalesReport(
  Iterable<Txn> txns,
  Iterable<Refund> refunds, {
  required DateTime from,
  required DateTime to,
  int topN = 5,
}) {
  bool inRange(DateTime t) => !t.isBefore(from) && t.isBefore(to);

  var gross = 0, refundTotal = 0, count = 0, cash = 0, qris = 0, items = 0;
  final products = <String, _Acc>{};
  final days = <DateTime, _DayAcc>{};

  // Hari-hari dalam rentang selalu muncul, juga yang kosong.
  for (var d = startOfDay(from); d.isBefore(to); d = DateTime(d.year, d.month, d.day + 1)) {
    days[d] = _DayAcc();
  }

  for (final t in txns) {
    if (!inRange(t.time)) continue;
    gross += t.total;
    if (t.method == PayMethod.cash) {
      cash += t.total;
    } else {
      qris += t.total;
    }
    final day = days.putIfAbsent(startOfDay(t.time), _DayAcc.new);
    day.net += t.total;
    if (t.status == TxnStatus.voided) continue;
    count++;
    day.count++;
    for (final l in t.lines) {
      final remaining = l.qty - (t.returnedQty[l.productId] ?? 0);
      if (remaining <= 0) continue;
      items += remaining;
      final a = products.putIfAbsent(l.productId, () => _Acc(l.name));
      a.qty += remaining;
      a.revenue += (l.total * remaining / l.qty).round();
    }
  }

  for (final r in refunds) {
    if (!inRange(r.time)) continue;
    refundTotal += r.amount;
    days.putIfAbsent(startOfDay(r.time), _DayAcc.new).net -= r.amount;
  }

  final top = [
    for (final e in products.entries) ProductSales(e.key, e.value.name, e.value.qty, e.value.revenue)
  ]..sort((a, b) {
      final c = b.qty.compareTo(a.qty);
      return c != 0 ? c : b.revenue.compareTo(a.revenue);
    });

  final dayList = [
    for (final e in days.entries) DaySales(e.key, e.value.net, e.value.count)
  ]..sort((a, b) => a.day.compareTo(b.day));

  return SalesReport(
    from: from,
    to: to,
    gross: gross,
    refunds: refundTotal,
    txnCount: count,
    cashSales: cash,
    qrisSales: qris,
    itemsSold: items,
    topProducts: top.take(topN).toList(),
    daily: dayList,
  );
}

class _Acc {
  _Acc(this.name);
  final String name;
  int qty = 0;
  int revenue = 0;
}

class _DayAcc {
  int net = 0;
  int count = 0;
}
