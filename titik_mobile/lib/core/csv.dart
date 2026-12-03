import '../data/models.dart';

/// Satu sel CSV (RFC 4180). Sel yang diawali = + - @ diberi tanda petik agar tidak
/// dibaca sebagai rumus oleh Excel atau Sheets (nama produk dan kasir bisa diisi pengguna).
String csvCell(Object? v) {
  var s = v?.toString() ?? '';
  if (s.isNotEmpty && '=+-@\t\r'.contains(s[0]) && num.tryParse(s) == null) {
    s = "'$s";
  }
  if (s.contains(',') ||
      s.contains('"') ||
      s.contains('\n') ||
      s.contains('\r')) {
    s = '"${s.replaceAll('"', '""')}"';
  }
  return s;
}

String _two(int n) => n.toString().padLeft(2, '0');
String csvTime(DateTime t) =>
    '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}';

String _method(PayMethod m) => m == PayMethod.cash ? 'Tunai' : 'QRIS';

String txnStatusLabel(TxnStatus s) => switch (s) {
      TxnStatus.paid => 'Lunas',
      TxnStatus.voided => 'Void',
      TxnStatus.returned => 'Retur',
    };

/// Daftar transaksi sebagai CSV, satu baris per transaksi. Angka dalam rupiah bulat.
String transactionsCsv(Iterable<Txn> txns) {
  const head = [
    'Nomor',
    'Waktu',
    'Kasir',
    'Metode',
    'Status',
    'Jumlah item',
    'Subtotal',
    'Diskon item',
    'Diskon transaksi',
    'Pajak',
    'Total',
    'Dibayar',
    'Dikembalikan',
  ];
  final b = StringBuffer()..write('${head.map(csvCell).join(',')}\r\n');
  for (final t in txns) {
    final row = [
      t.id,
      csvTime(t.time),
      t.cashierName,
      _method(t.method),
      txnStatusLabel(t.status),
      t.itemCount,
      t.totals.subtotal,
      t.totals.itemDiscount,
      t.totals.txnDiscount,
      t.totals.tax,
      t.total,
      t.paid,
      t.refunded,
    ];
    b.write('${row.map(csvCell).join(',')}\r\n');
  }
  return b.toString();
}
