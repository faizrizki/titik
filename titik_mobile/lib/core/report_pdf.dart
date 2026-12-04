import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'format.dart';
import 'report.dart';

String _ascii(String s) => s
    .replaceAll('−', '-')
    .replaceAll(RegExp(r'[^ -ÿ]'), '?');

String _rp(int v) => _ascii(rupiah(v));

/// Laporan penjualan A4 untuk dibagikan atau dicetak. Memakai font bawaan PDF
/// (Latin-1), jadi teks sengaja dibuat tanpa tanda baca di luar ASCII.
Future<Uint8List> buildReportPdf(
  SalesReport r, {
  required String business,
  String branch = '',
  required String preparedBy,
  required DateTime generatedAt,
  String note = '',
}) async {
  final doc = pw.Document(title: 'Laporan penjualan - ${_ascii(business)}');
  final lastDay = r.to.subtract(const Duration(days: 1));
  final sameDay = startOfDay(r.from) == startOfDay(lastDay);
  final period = sameDay ? tanggalHari(r.from) : '${tanggal(r.from)} - ${tanggal(lastDay)}';

  pw.Widget kv(String k, String v, {bool bold = false}) => pw.Padding(
        padding: const pw.EdgeInsets.symmetric(vertical: 2),
        child: pw.Row(mainAxisAlignment: pw.MainAxisAlignment.spaceBetween, children: [
          pw.Text(k, style: pw.TextStyle(fontWeight: bold ? pw.FontWeight.bold : null)),
          pw.Text(v, style: pw.TextStyle(fontWeight: bold ? pw.FontWeight.bold : null)),
        ]),
      );

  pw.Widget h(String t) => pw.Padding(
        padding: const pw.EdgeInsets.only(top: 16, bottom: 6),
        child: pw.Text(t, style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold)),
      );

  pw.Widget table(List<String> head, List<List<String>> rows, {int textCols = 1}) => pw.TableHelper.fromTextArray(
        headers: head,
        data: rows,
        headerStyle: pw.TextStyle(fontWeight: pw.FontWeight.bold, fontSize: 10),
        cellStyle: const pw.TextStyle(fontSize: 10),
        headerDecoration: const pw.BoxDecoration(color: PdfColors.grey200),
        cellAlignments: {
          for (var i = 0; i < head.length; i++)
            i: i < textCols ? pw.Alignment.centerLeft : pw.Alignment.centerRight,
        },
        border: const pw.TableBorder(
            horizontalInside: pw.BorderSide(color: PdfColors.grey300, width: .5)),
      );

  doc.addPage(pw.MultiPage(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.all(40),
    footer: (c) => pw.Align(
      alignment: pw.Alignment.centerRight,
      child: pw.Text('Halaman ${c.pageNumber} dari ${c.pagesCount}',
          style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey600)),
    ),
    build: (_) => [
      pw.Text(_ascii(business), style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold)),
      if (branch.isNotEmpty) pw.Text(_ascii(branch), style: const pw.TextStyle(color: PdfColors.grey700)),
      pw.SizedBox(height: 8),
      pw.Text('Laporan penjualan', style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
      pw.Text(period),
      pw.Text('Dibuat ${tanggal(generatedAt)} ${hhmm(generatedAt)} oleh ${_ascii(preparedBy)}',
          style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey600)),
      h('Ringkasan'),
      kv('Penjualan kotor', _rp(r.gross)),
      kv('Pengembalian (retur/void)', '-${_rp(r.refunds)}'),
      pw.Divider(),
      kv('Penjualan bersih', _rp(r.net), bold: true),
      pw.SizedBox(height: 6),
      kv('Jumlah transaksi', '${r.txnCount}'),
      kv('Rata-rata per transaksi', _rp(r.average)),
      kv('Item terjual', '${r.itemsSold}'),
      h('Metode pembayaran'),
      kv('Tunai', _rp(r.cashSales)),
      kv('QRIS', _rp(r.qrisSales)),
      if (r.daily.length > 1) ...[
        h('Penjualan bersih per hari'),
        table(
          ['Tanggal', 'Transaksi', 'Bersih'],
          [for (final d in r.daily) [tanggal(d.day), '${d.txnCount}', _rp(d.net)]],
        ),
      ],
      h('Produk terlaris'),
      if (r.topProducts.isEmpty)
        pw.Text('Belum ada penjualan pada periode ini.')
      else
        table(
          ['#', 'Produk', 'Terjual', 'Nilai'],
          textCols: 2,
          [
            for (var i = 0; i < r.topProducts.length; i++)
              [
                '${i + 1}',
                _ascii(r.topProducts[i].name),
                '${r.topProducts[i].qty}',
                _rp(r.topProducts[i].revenue),
              ],
          ],
        ),
      if (note.isNotEmpty) ...[
        pw.SizedBox(height: 16),
        pw.Text(note, style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey600)),
      ],
    ],
  ));
  return doc.save();
}
