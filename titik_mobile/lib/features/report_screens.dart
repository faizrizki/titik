import 'package:flutter/material.dart';
import 'package:printing/printing.dart';

import '../core/format.dart';
import '../core/report.dart';
import '../core/report_pdf.dart';
import '../core/theme.dart';
import '../core/widgets.dart';
import '../data/app_state.dart';

/// Hanya manajer dan owner yang boleh melihat ringkasan penjualan.
bool canSeeReport(String role) => role == 'manager' || role == 'owner';

enum ReportRange { today, week }

/// Ringkasan penjualan dari data lokal. Manajer: hari ini. Owner: hari ini dan 7 hari.
class ReportScreen extends StatefulWidget {
  const ReportScreen({super.key});
  @override
  State<ReportScreen> createState() => _ReportScreenState();
}

class _ReportScreenState extends State<ReportScreen> {
  ReportRange _range = ReportRange.today;

  Future<void> _sharePdf(AppState s, SalesReport r) async {
    final msg = ScaffoldMessenger.of(context);
    try {
      final now = s.now();
      final bytes = await buildReportPdf(
        r,
        business: s.businessName,
        branch: s.branch,
        preparedBy: s.session?.name ?? '-',
        generatedAt: now,
        note: AppState.demoMode || !s.canReadAllSales
            ? 'Dihitung dari data di perangkat ini.'
            : 'Dihitung dari transaksi semua perangkat yang sudah tersinkron.',
      );
      final d = r.from;
      final stamp = '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';
      await Printing.sharePdf(bytes: bytes, filename: 'laporan-penjualan-$stamp.pdf');
    } catch (e) {
      msg.showSnackBar(SnackBar(content: Text('Gagal membuat PDF: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    if (!canSeeReport(s.role)) {
      return const Screen(
        title: 'Ringkasan penjualan',
        child: TkBanner(
          'Khusus manajer dan owner',
          body: 'Masuk dengan akun manajer atau owner untuk melihat ringkasan penjualan.',
        ),
      );
    }
    final isOwner = s.role == 'owner';
    final range = isOwner ? _range : ReportRange.today;

    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final today = startOfDay(s.now());
        final tomorrow = DateTime(today.year, today.month, today.day + 1);
        final from = range == ReportRange.today
            ? today
            : DateTime(today.year, today.month, today.day - 6);
        final r = buildSalesReport(s.txns, s.refunds, from: from, to: tomorrow);

        return Screen(
          title: 'Ringkasan penjualan',
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (isOwner) ...[
              TkSegmented<ReportRange>(
                options: const [(ReportRange.today, 'Hari ini'), (ReportRange.week, '7 hari')],
                value: range,
                onChanged: (v) => setState(() => _range = v),
              ),
              gap16,
            ],
            Text(
              range == ReportRange.today
                  ? tanggalHari(today)
                  : '${tanggal(from)} – ${tanggal(today)}',
              style: const TextStyle(color: TK.mut, fontSize: 13),
            ),
            gap8,
            ReportNetCard(r),
            gap12,
            Row(children: [
              Expanded(child: ReportStat('Transaksi', '${r.txnCount}')),
              const SizedBox(width: 10),
              Expanded(child: ReportStat('Rata-rata', rupiah(r.average))),
              const SizedBox(width: 10),
              Expanded(child: ReportStat('Item terjual', '${r.itemsSold}')),
            ]),
            gap16,
            const Cap('Metode pembayaran'),
            ReportMethodCard(r),
            if (range == ReportRange.week) ...[
              gap16,
              const Cap('Penjualan bersih per hari'),
              ReportDailyChart(r),
            ],
            gap16,
            const Cap('Produk terlaris'),
            ReportTopProducts(r),
            gap16,
            TkButton('Bagikan sebagai PDF',
                icon: Icons.picture_as_pdf_outlined,
                kind: BtnKind.outline,
                onPressed: () => _sharePdf(s, r)),
            gap16,
            Text(
              '${AppState.demoMode || !s.canReadAllSales ? 'Dihitung dari data di perangkat ini.' : 'Dihitung dari transaksi semua perangkat yang sudah tersinkron.'} '
              '${isOwner ? 'Owner melihat hingga 7 hari.' : 'Laporan 7 hari khusus owner.'}',
              style: const TextStyle(fontSize: 12, color: TK.mut),
            ),
          ]),
        );
      },
    );
  }
}

class ReportNetCard extends StatelessWidget {
  const ReportNetCard(this.r, {super.key});
  final SalesReport r;
  @override
  Widget build(BuildContext context) => TkCard(
        color: TK.g50,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Penjualan bersih',
              style: TextStyle(color: TK.gd, fontWeight: FontWeight.w600, fontSize: 13)),
          const SizedBox(height: 4),
          Text(rupiah(r.net),
              style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800, color: TK.gd)),
          const SizedBox(height: 8),
          InfoRow('Penjualan kotor', rupiah(r.gross)),
          InfoRow('Void dan retur', r.refunds == 0 ? 'Rp0' : '−${rupiah(r.refunds)}',
              color: r.refunds == 0 ? null : TK.bad),
        ]),
      );
}

class ReportStat extends StatelessWidget {
  const ReportStat(this.label, this.value, {super.key});
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => TkCard(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(fontSize: 12, color: TK.mut)),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(value,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          ),
        ]),
      );
}

class ReportMethodCard extends StatelessWidget {
  const ReportMethodCard(this.r, {super.key});
  final SalesReport r;
  @override
  Widget build(BuildContext context) {
    final total = r.cashSales + r.qrisSales;
    final cashFlex = total == 0 ? 1 : r.cashSales;
    final qrisFlex = total == 0 ? 1 : r.qrisSales;
    return TkCard(
      child: Column(children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: SizedBox(
            height: 10,
            child: total == 0
                ? Container(color: TK.neutralBg)
                : Row(children: [
                    if (r.cashSales > 0)
                      Expanded(flex: cashFlex, child: Container(color: TK.g)),
                    if (r.qrisSales > 0)
                      Expanded(flex: qrisFlex, child: Container(color: const Color(0xFF7FB8A4))),
                  ]),
          ),
        ),
        const SizedBox(height: 10),
        InfoRow('Tunai', rupiah(r.cashSales)),
        InfoRow('QRIS', rupiah(r.qrisSales)),
      ]),
    );
  }
}

class ReportDailyChart extends StatelessWidget {
  const ReportDailyChart(this.r, {super.key});
  final SalesReport r;
  static const _hariPendek = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];

  @override
  Widget build(BuildContext context) {
    final maxV = r.daily.fold<int>(0, (m, d) => d.net > m ? d.net : m);
    final n = r.daily.length;
    final dense = n > 10; // 30 hari: tanpa angka per batang, label tanggal berselang
    return TkCard(
      child: SizedBox(
        height: 150,
        child: LayoutBuilder(builder: (context, c) {
          final barW = (c.maxWidth / n * 0.62).clamp(3.0, 22.0);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              for (var i = 0; i < n; i++)
                Expanded(
                  child: Semantics(
                    label:
                        '${tanggal(r.daily[i].day)}: ${rupiah(r.daily[i].net)}, ${r.daily[i].txnCount} transaksi',
                    child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
                      if (!dense)
                        Text(r.daily[i].net <= 0 ? '' : _short(r.daily[i].net),
                            style: const TextStyle(fontSize: 10, color: TK.mut)),
                      const SizedBox(height: 4),
                      Container(
                        width: barW,
                        height: maxV == 0 || r.daily[i].net <= 0 ? 2 : 90 * r.daily[i].net / maxV,
                        decoration: BoxDecoration(
                          color: i == n - 1 ? TK.g : const Color(0xFF7FB8A4),
                          borderRadius: BorderRadius.circular(barW < 8 ? 2 : 4),
                        ),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        height: 14,
                        child: dense
                            ? (i % 5 == 0 || i == n - 1
                                ? OverflowBox(
                                    maxWidth: 40,
                                    child: Text('${r.daily[i].day.day}',
                                        style: const TextStyle(fontSize: 10, color: TK.mut)))
                                : null)
                            : Text(_hariPendek[r.daily[i].day.weekday - 1],
                                style: const TextStyle(fontSize: 11, color: TK.mut)),
                      ),
                    ]),
                  ),
                ),
            ],
          );
        }),
      ),
    );
  }

  /// 1.250.000 -> "1,3jt", 480.000 -> "480rb".
  static String _short(int v) {
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1).replaceAll('.', ',')}jt';
    return '${(v / 1000).round()}rb';
  }
}

class ReportTopProducts extends StatelessWidget {
  const ReportTopProducts(this.r, {super.key});
  final SalesReport r;
  @override
  Widget build(BuildContext context) {
    if (r.topProducts.isEmpty) {
      return const TkCard(
        child: Text('Belum ada penjualan pada periode ini.', style: TextStyle(color: TK.mut)),
      );
    }
    return TkCard(
      padding: EdgeInsets.zero,
      child: Column(children: [
        for (var i = 0; i < r.topProducts.length; i++) ...[
          if (i > 0) const Divider(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(children: [
              CircleAvatar(
                  radius: 13,
                  backgroundColor: TK.g50,
                  child: Text('${i + 1}',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w700, color: TK.gd))),
              const SizedBox(width: 12),
              Expanded(
                  child: Text(r.topProducts[i].name,
                      style: const TextStyle(fontWeight: FontWeight.w600))),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text('${r.topProducts[i].qty} terjual',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                Text(rupiah(r.topProducts[i].revenue),
                    style: const TextStyle(fontSize: 12, color: TK.mut)),
              ]),
            ]),
          ),
        ],
      ]),
    );
  }
}
