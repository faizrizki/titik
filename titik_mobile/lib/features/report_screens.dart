import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/report.dart';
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
            _NetCard(r),
            gap12,
            Row(children: [
              Expanded(child: _Stat('Transaksi', '${r.txnCount}')),
              const SizedBox(width: 10),
              Expanded(child: _Stat('Rata-rata', rupiah(r.average))),
              const SizedBox(width: 10),
              Expanded(child: _Stat('Item terjual', '${r.itemsSold}')),
            ]),
            gap16,
            const Cap('Metode pembayaran'),
            _MethodCard(r),
            if (range == ReportRange.week) ...[
              gap16,
              const Cap('Penjualan bersih per hari'),
              _DailyChart(r),
            ],
            gap16,
            const Cap('Produk terlaris'),
            _TopProducts(r),
            gap16,
            Text(
              isOwner
                  ? 'Dihitung dari data di perangkat ini. Owner melihat hingga 7 hari.'
                  : 'Dihitung dari data di perangkat ini. Laporan 7 hari khusus owner.',
              style: const TextStyle(fontSize: 12, color: TK.mut),
            ),
          ]),
        );
      },
    );
  }
}

class _NetCard extends StatelessWidget {
  const _NetCard(this.r);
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

class _Stat extends StatelessWidget {
  const _Stat(this.label, this.value);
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

class _MethodCard extends StatelessWidget {
  const _MethodCard(this.r);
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

class _DailyChart extends StatelessWidget {
  const _DailyChart(this.r);
  final SalesReport r;
  static const _hariPendek = ['Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'];

  @override
  Widget build(BuildContext context) {
    final maxV = r.daily.fold<int>(0, (m, d) => d.net > m ? d.net : m);
    return TkCard(
      child: SizedBox(
        height: 150,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            for (final d in r.daily)
              Expanded(
                child: Semantics(
                  label: '${tanggal(d.day)}: ${rupiah(d.net)}, ${d.txnCount} transaksi',
                  child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [
                    Text(d.net <= 0 ? '' : _short(d.net),
                        style: const TextStyle(fontSize: 10, color: TK.mut)),
                    const SizedBox(height: 4),
                    Container(
                      width: 22,
                      height: maxV == 0 ? 2 : (d.net <= 0 ? 2 : 90 * d.net / maxV),
                      decoration: BoxDecoration(
                        color: d.day == r.daily.last.day ? TK.g : const Color(0xFF7FB8A4),
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(_hariPendek[d.day.weekday - 1],
                        style: const TextStyle(fontSize: 11, color: TK.mut)),
                  ]),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 1.250.000 -> "1,3jt", 480.000 -> "480rb".
  static String _short(int v) {
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1).replaceAll('.', ',')}jt';
    return '${(v / 1000).round()}rb';
  }
}

class _TopProducts extends StatelessWidget {
  const _TopProducts(this.r);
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
