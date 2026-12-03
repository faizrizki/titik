import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/csv.dart';
import '../core/file_download.dart';
import '../core/format.dart';
import '../core/report.dart';
import '../core/theme.dart';
import '../core/widgets.dart';
import '../data/app_state.dart';
import '../data/backend.dart';
import '../data/models.dart';
import 'report_screens.dart';

/// Web admin untuk owner dan manajer: dasbor penjualan dan kelola produk.
/// Tata letak lebar (menu samping) di desktop, menu bawah di layar sempit.
class AdminScreen extends StatefulWidget {
  const AdminScreen({super.key});
  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> {
  int _tab = 0;
  static const _wide = 840.0;
  static const _items = [
    (Icons.dashboard_outlined, Icons.dashboard_rounded, 'Dasbor'),
    (Icons.inventory_2_outlined, Icons.inventory_2_rounded, 'Produk'),
    (Icons.receipt_long_outlined, Icons.receipt_long_rounded, 'Transaksi'),
  ];
  final _sel = RangeSel();

  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    if (!canSeeReport(s.role)) {
      return const Screen(
        title: 'Admin',
        child: TkBanner('Khusus manajer dan owner',
            body: 'Masuk dengan akun manajer atau owner untuk membuka admin.'),
      );
    }
    final wide = MediaQuery.sizeOf(context).width >= _wide;
    final body = switch (_tab) {
      0 => AdminDashboard(sel: _sel),
      1 => const AdminProducts(),
      _ => AdminTransactions(sel: _sel),
    };
    return Scaffold(
      backgroundColor: TK.bg,
      appBar: AppBar(
        title: Text('Admin · ${s.session?.businessName ?? ''}'),
        backgroundColor: TK.bg,
      ),
      body: SafeArea(
        child: wide
            ? Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                NavigationRail(
                  backgroundColor: TK.bg,
                  selectedIndex: _tab,
                  labelType: NavigationRailLabelType.all,
                  onDestinationSelected: (i) => setState(() => _tab = i),
                  destinations: [
                    for (final e in _items)
                      NavigationRailDestination(
                          icon: Icon(e.$1),
                          selectedIcon: Icon(e.$2),
                          label: Text(e.$3)),
                  ],
                ),
                const VerticalDivider(width: 1, color: TK.line),
                Expanded(child: body),
              ])
            : body,
      ),
      bottomNavigationBar: wide
          ? null
          : NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: (i) => setState(() => _tab = i),
              destinations: [
                for (final e in _items)
                  NavigationDestination(
                      icon: Icon(e.$1), selectedIcon: Icon(e.$2), label: e.$3),
              ],
            ),
    );
  }
}

/// Isi halaman: dipusatkan dan dibatasi lebarnya agar tetap enak dibaca di monitor lebar.
class _Page extends StatelessWidget {
  const _Page({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 1100), child: child),
        ),
      );
}

// ===================== Dasbor =====================

enum AdminRange { today, week, month, custom }

/// Rentang tanggal yang dipakai bersama Dasbor dan Transaksi.
class RangeSel {
  RangeSel({this.range = AdminRange.week, this.custom});
  AdminRange range;
  DateTimeRange? custom;

  /// [from, to): `to` eksklusif, jadi hari terakhir ikut dihitung penuh.
  (DateTime, DateTime) bounds(DateTime now) {
    final today = startOfDay(now);
    DateTime back(int n) => DateTime(today.year, today.month, today.day - n);
    final tomorrow = back(-1);
    switch (range) {
      case AdminRange.today:
        return (today, tomorrow);
      case AdminRange.week:
        return (back(6), tomorrow);
      case AdminRange.month:
        return (back(29), tomorrow);
      case AdminRange.custom:
        final c = custom;
        if (c == null) return (back(6), tomorrow);
        final end = startOfDay(c.end);
        return (
          startOfDay(c.start),
          DateTime(end.year, end.month, end.day + 1)
        );
    }
  }
}

class _RangeChips extends StatelessWidget {
  const _RangeChips(this.sel, {required this.onChanged});
  final RangeSel sel;
  final VoidCallback onChanged;

  static const _labels = {
    AdminRange.today: 'Hari ini',
    AdminRange.week: '7 hari',
    AdminRange.month: '30 hari',
    AdminRange.custom: 'Pilih tanggal',
  };

  Future<void> _pick(BuildContext context) async {
    final now = AppState.I.now();
    final d = await showDateRangePicker(
      context: context,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
      initialDateRange: sel.custom,
    );
    if (d != null) {
      sel
        ..custom = d
        ..range = AdminRange.custom;
      onChanged();
    }
  }

  @override
  Widget build(BuildContext context) =>
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final e in _labels.entries)
          ChoiceChip(
            label: Text(e.key == AdminRange.custom &&
                    sel.custom != null &&
                    sel.range == e.key
                ? '${tanggal(sel.custom!.start)} – ${tanggal(sel.custom!.end)}'
                : e.value),
            selected: sel.range == e.key,
            onSelected: (_) {
              if (e.key == AdminRange.custom) {
                _pick(context);
              } else {
                sel.range = e.key;
                onChanged();
              }
            },
          ),
      ]);
}

class AdminDashboard extends StatefulWidget {
  const AdminDashboard({super.key, required this.sel});
  final RangeSel sel;
  @override
  State<AdminDashboard> createState() => _AdminDashboardState();
}

class _AdminDashboardState extends State<AdminDashboard> {
  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final (from, to) = widget.sel.bounds(s.now());
        final r = buildSalesReport(s.txns, s.refunds, from: from, to: to);
        final last = to.subtract(const Duration(days: 1));
        final multi = r.daily.length > 1;
        final left =
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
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
        ]);
        final right =
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (multi) ...[
            const Cap('Penjualan bersih per hari'),
            ReportDailyChart(r),
            gap16,
          ],
          const Cap('Produk terlaris'),
          ReportTopProducts(r),
        ]);
        return LayoutBuilder(builder: (context, c) {
          final twoCol = c.maxWidth >= 760;
          return _Page(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _RangeChips(widget.sel, onChanged: () => setState(() {})),
              gap8,
              Text(
                  multi
                      ? '${tanggal(from)} – ${tanggal(last)}'
                      : tanggalHari(from),
                  style: const TextStyle(color: TK.mut, fontSize: 13)),
              gap12,
              if (twoCol)
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: left),
                  const SizedBox(width: 20),
                  Expanded(child: right),
                ])
              else ...[left, gap16, right],
              gap16,
              Text(
                  AppState.demoMode
                      ? 'Dihitung dari data di perangkat ini.'
                      : 'Dihitung dari transaksi semua perangkat yang sudah tersinkron.',
                  style: const TextStyle(fontSize: 12, color: TK.mut)),
            ]),
          );
        });
      },
    );
  }
}

// ===================== Produk =====================

class AdminProducts extends StatefulWidget {
  const AdminProducts({super.key});
  @override
  State<AdminProducts> createState() => _AdminProductsState();
}

class _AdminProductsState extends State<AdminProducts> {
  String _q = '';

  Future<void> _edit([Product? p]) async {
    final msg = await showDialog<String>(
      context: context,
      builder: (_) => ProductDialog(product: p),
    );
    if (msg != null && mounted) toast(context, msg);
  }

  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final list = s.search(_q);
        return _Page(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: TextField(
                  decoration: InputDecoration(
                    hintText: 'Cari produk',
                    prefixIcon: const Icon(Icons.search),
                    filled: true,
                    fillColor: Colors.white,
                    contentPadding: const EdgeInsets.symmetric(vertical: 14),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: TK.line)),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: TK.line)),
                  ),
                  onChanged: (v) => setState(() => _q = v),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 170,
                child: TkButton('Tambah produk',
                    icon: Icons.add, small: true, onPressed: _edit),
              ),
            ]),
            gap12,
            Text('${list.length} produk',
                style: const TextStyle(color: TK.mut, fontSize: 13)),
            gap8,
            if (list.isEmpty)
              const TkCard(
                  child: Text('Tidak ada produk yang cocok.',
                      style: TextStyle(color: TK.mut)))
            else
              TkCard(
                padding: EdgeInsets.zero,
                child: Column(children: [
                  for (var i = 0; i < list.length; i++) ...[
                    if (i > 0) const Divider(height: 1),
                    _ProductRow(list[i],
                        stock: s.stock[list[i].id] ?? 0,
                        onEdit: () => _edit(list[i])),
                  ],
                ]),
              ),
          ]),
        );
      },
    );
  }
}

class _ProductRow extends StatelessWidget {
  const _ProductRow(this.p, {required this.stock, required this.onEdit});
  final Product p;
  final int stock;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final low = stock <= p.minStock;
    return InkWell(
      onTap: onEdit,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(children: [
          Expanded(
            flex: 4,
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text('${p.sku}${p.category.isEmpty ? '' : ' · ${p.category}'}',
                  style: const TextStyle(fontSize: 12, color: TK.mut)),
            ]),
          ),
          Expanded(
            flex: 2,
            child: Text(rupiah(p.price),
                textAlign: TextAlign.right,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          Expanded(
            flex: 2,
            child: Text('Stok $stock',
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 13, color: low ? TK.bad : TK.mut)),
          ),
          const SizedBox(width: 8),
          const Icon(Icons.edit_outlined, size: 18, color: TK.g),
        ]),
      ),
    );
  }
}

/// Tambah atau ubah produk. Menutup dengan pesan sukses (untuk toast) atau null bila dibatalkan.
class ProductDialog extends StatefulWidget {
  const ProductDialog({super.key, this.product});
  final Product? product;
  @override
  State<ProductDialog> createState() => _ProductDialogState();
}

class _ProductDialogState extends State<ProductDialog> {
  late final _name = TextEditingController(text: widget.product?.name ?? '');
  late final _sku = TextEditingController(text: widget.product?.sku ?? '');
  late final _price = TextEditingController(
      text:
          widget.product == null ? '' : groupThousands(widget.product!.price));
  final _stock = TextEditingController(text: '0');
  late final _catText =
      TextEditingController(text: widget.product?.category ?? '');
  String? _catId;
  final _scroll = ScrollController();
  String? _error;
  bool _busy = false;

  bool get _editing => widget.product != null;

  /// Galat tampil di atas formulir dan digulir ke sana: saat keyboard terbuka
  /// dialog pendek, jadi pesan di bawah tidak akan terlihat.
  void _fail(String message) {
    if (!mounted) return;
    FocusScope.of(context).unfocus();
    setState(() => _error = message);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.animateTo(0,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<ProductCategory> get _cats => AppState.I.categories;

  @override
  void initState() {
    super.initState();
    if (_cats.isNotEmpty) {
      final cur = widget.product?.categoryId;
      _catId = _cats.any((c) => c.id == cur) ? cur : _cats.first.id;
    }
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    final sku = _sku.text.trim();
    if (name.isEmpty || sku.isEmpty || _price.text.trim().isEmpty) {
      _fail('Nama, SKU, dan harga wajib diisi.');
      return;
    }
    final price = parseRupiah(_price.text);
    final stock = int.tryParse(_stock.text.trim()) ?? 0;
    final catName = _catId != null
        ? _cats.firstWhere((c) => c.id == _catId).name
        : _catText.text.trim();
    setState(() {
      _busy = true;
      _error = null;
    });
    final s = AppState.I;
    try {
      if (_editing) {
        await s.updateProduct(widget.product!.id,
            name: name,
            categoryId: _catId ?? '',
            categoryName: catName,
            price: price);
      } else {
        await s.createProduct(
            sku: sku,
            name: name,
            categoryId: _catId ?? '',
            categoryName: catName,
            price: price,
            initialStock: stock);
      }
      if (mounted) {
        Navigator.pop(
            context, _editing ? 'Produk diperbarui' : 'Produk ditambahkan');
      }
    } on SyncException catch (e) {
      _fail(e.message);
    } on BusinessRuleException catch (e) {
      _fail(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deactivate() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Nonaktifkan produk?'),
        content: Text(
            '${widget.product!.name} hilang dari katalog kasir. Transaksi lama tetap utuh.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Batal')),
          TextButton(
              onPressed: () => Navigator.pop(c, true),
              child:
                  const Text('Nonaktifkan', style: TextStyle(color: TK.bad))),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await AppState.I.deactivateProduct(widget.product!.id);
      if (mounted) Navigator.pop(context, 'Produk dinonaktifkan');
    } on SyncException catch (e) {
      _fail(e.message);
    } on BusinessRuleException catch (e) {
      _fail(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: TK.bg,
      title: Text(_editing ? 'Ubah produk' : 'Tambah produk'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          controller: _scroll,
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_error != null) ...[
                  Text(_error!,
                      style: const TextStyle(
                          color: TK.bad,
                          fontSize: 13,
                          fontWeight: FontWeight.w600)),
                  gap12,
                ],
                TkField(label: 'Nama produk', controller: _name),
                gap12,
                _editing
                    ? InfoRow('SKU', _sku.text)
                    : TkField(
                        label: 'SKU', controller: _sku, hint: 'mis. KOP-010'),
                gap12,
                if (_cats.isNotEmpty) ...[
                  const Text('Kategori',
                      style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: TK.mut)),
                  const SizedBox(height: 6),
                  DropdownButtonFormField<String>(
                    value: _catId,
                    items: [
                      for (final c in _cats)
                        DropdownMenuItem(value: c.id, child: Text(c.name))
                    ],
                    onChanged: (v) => setState(() => _catId = v),
                  ),
                ] else
                  TkField(label: 'Kategori', controller: _catText),
                gap12,
                TkField(
                    label: 'Harga',
                    controller: _price,
                    prefix: 'Rp',
                    keyboard: TextInputType.number,
                    thousands: true),
                if (!_editing) ...[
                  gap12,
                  TkField(
                      label: 'Stok awal',
                      controller: _stock,
                      keyboard: TextInputType.number,
                      digitsOnly: true),
                ],
              ]),
        ),
      ),
      actions: [
        if (_editing)
          TextButton(
              onPressed: _busy ? null : _deactivate,
              child:
                  const Text('Nonaktifkan', style: TextStyle(color: TK.bad))),
        TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Batal')),
        FilledButton(
            onPressed: _busy ? null : _save,
            style: FilledButton.styleFrom(backgroundColor: TK.g),
            child: Text(_busy ? 'Menyimpan…' : 'Simpan')),
      ],
    );
  }
}

// ===================== Transaksi =====================

class AdminTransactions extends StatefulWidget {
  const AdminTransactions({super.key, required this.sel});
  final RangeSel sel;
  @override
  State<AdminTransactions> createState() => _AdminTransactionsState();
}

class _AdminTransactionsState extends State<AdminTransactions> {
  PayMethod? _method;
  TxnStatus? _status;
  String _q = '';
  static const _maxRows = 200;

  List<Txn> _filtered(AppState s) {
    final (from, to) = widget.sel.bounds(s.now());
    final q = _q.trim().toLowerCase();
    final l = [
      for (final t in s.txns)
        if (!t.time.isBefore(from) &&
            t.time.isBefore(to) &&
            (_method == null || t.method == _method) &&
            (_status == null || t.status == _status) &&
            (q.isEmpty ||
                t.id.toLowerCase().contains(q) ||
                t.cashierName.toLowerCase().contains(q) ||
                t.lines.any((x) => x.name.toLowerCase().contains(q))))
          t
    ]..sort((a, b) => b.time.compareTo(a.time));
    return l;
  }

  String _stamp(DateTime d) =>
      '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  Future<void> _export(List<Txn> list) async {
    final (from, to) = widget.sel.bounds(AppState.I.now());
    final last = to.subtract(const Duration(days: 1));
    final name = 'transaksi_${_stamp(from)}-${_stamp(last)}.csv';
    final csv = transactionsCsv(list.reversed); // urut waktu naik
    final ok = await downloadTextFile(name, csv);
    if (!mounted) return;
    if (ok) {
      toast(context, '${list.length} transaksi diunduh ($name)');
    } else {
      await Clipboard.setData(ClipboardData(text: csv));
      if (mounted) {
        toast(context, 'CSV ${list.length} transaksi disalin ke clipboard');
      }
    }
  }

  Widget _filterRow<T>(String label, T? value, List<(T?, String)> opts,
          ValueChanged<T?> on) =>
      Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(label, style: const TextStyle(color: TK.mut, fontSize: 13)),
            for (final o in opts)
              ChoiceChip(
                  label: Text(o.$2),
                  selected: value == o.$1,
                  onSelected: (_) => on(o.$1)),
          ]);

  @override
  Widget build(BuildContext context) {
    final s = AppState.I;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final list = _filtered(s);
        final shown = list.take(_maxRows).toList();
        final sum = list
            .where((t) => t.status != TxnStatus.voided)
            .fold<int>(0, (a, t) => a + t.total);
        return _Page(
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _RangeChips(widget.sel, onChanged: () => setState(() {})),
            gap12,
            Row(children: [
              Expanded(
                child: TextField(
                  decoration: InputDecoration(
                    hintText: 'Cari nomor, kasir, atau produk',
                    prefixIcon: const Icon(Icons.search),
                    filled: true,
                    fillColor: Colors.white,
                    contentPadding: const EdgeInsets.symmetric(vertical: 14),
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: TK.line)),
                    enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14),
                        borderSide: const BorderSide(color: TK.line)),
                  ),
                  onChanged: (v) => setState(() => _q = v),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 150,
                child: TkButton('Ekspor CSV',
                    icon: Icons.download_rounded,
                    small: true,
                    onPressed: list.isEmpty ? null : () => _export(list)),
              ),
            ]),
            gap12,
            _filterRow<PayMethod>(
                'Metode',
                _method,
                const [
                  (null, 'Semua'),
                  (PayMethod.cash, 'Tunai'),
                  (PayMethod.qris, 'QRIS'),
                ],
                (v) => setState(() => _method = v)),
            gap8,
            _filterRow<TxnStatus>(
                'Status',
                _status,
                const [
                  (null, 'Semua'),
                  (TxnStatus.paid, 'Lunas'),
                  (TxnStatus.returned, 'Retur'),
                  (TxnStatus.voided, 'Void'),
                ],
                (v) => setState(() => _status = v)),
            gap12,
            Text(
                '${list.length} transaksi · ${rupiah(sum)} (tanpa yang di-void)',
                style: const TextStyle(color: TK.mut, fontSize: 13)),
            gap8,
            if (list.isEmpty)
              const TkCard(
                  child: Text('Tidak ada transaksi pada filter ini.',
                      style: TextStyle(color: TK.mut)))
            else
              TkCard(
                padding: EdgeInsets.zero,
                child: Column(children: [
                  for (var i = 0; i < shown.length; i++) ...[
                    if (i > 0) const Divider(height: 1),
                    _TxnRow(shown[i], onTap: () => _detail(shown[i])),
                  ],
                ]),
              ),
            if (list.length > shown.length) ...[
              gap8,
              Text(
                  'Menampilkan $_maxRows terbaru. Ekspor CSV memuat semua ${list.length}.',
                  style: const TextStyle(fontSize: 12, color: TK.mut)),
            ],
          ]),
        );
      },
    );
  }

  Future<void> _detail(Txn t) => showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          backgroundColor: TK.bg,
          title: Text(t.id),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                InfoRow('Waktu', '${tanggal(t.time)} ${hhmm(t.time)}'),
                InfoRow('Kasir', t.cashierName.isEmpty ? '-' : t.cashierName),
                InfoRow(
                    'Metode', t.method == PayMethod.cash ? 'Tunai' : 'QRIS'),
                InfoRow('Status', txnStatusLabel(t.status)),
                const Divider(),
                for (final l in t.lines)
                  InfoRow('${l.qty} × ${l.name}', rupiah(l.total)),
                const Divider(),
                InfoRow('Subtotal', rupiah(t.totals.subtotal)),
                if (t.totals.itemDiscount + t.totals.txnDiscount > 0)
                  InfoRow('Diskon',
                      '−${rupiah(t.totals.itemDiscount + t.totals.txnDiscount)}'),
                if (t.totals.tax > 0) InfoRow('Pajak', rupiah(t.totals.tax)),
                InfoRow('Total', rupiah(t.total)),
                if (t.refunded > 0)
                  InfoRow('Dikembalikan', '−${rupiah(t.refunded)}',
                      color: TK.bad),
              ]),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c), child: const Text('Tutup'))
          ],
        ),
      );
}

class _TxnRow extends StatelessWidget {
  const _TxnRow(this.t, {required this.onTap});
  final Txn t;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final (tone, label) = switch (t.status) {
      TxnStatus.paid => (Tone.ok, 'Lunas'),
      TxnStatus.returned => (Tone.warn, 'Retur'),
      TxnStatus.voided => (Tone.bad, 'Void'),
    };
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(children: [
          Expanded(
            flex: 4,
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(t.id, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(
                  '${tanggal(t.time)} ${hhmm(t.time)}${t.cashierName.isEmpty ? '' : ' · ${t.cashierName}'}',
                  style: const TextStyle(fontSize: 12, color: TK.mut)),
            ]),
          ),
          Expanded(
            flex: 2,
            child: Text(t.method == PayMethod.cash ? 'Tunai' : 'QRIS',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13, color: TK.mut)),
          ),
          Expanded(
            flex: 3,
            child: Text(rupiah(t.total),
                textAlign: TextAlign.right,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 10),
          TkBadge(label, tone: tone),
        ]),
      ),
    );
  }
}
