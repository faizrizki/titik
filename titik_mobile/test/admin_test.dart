import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/demo_backend.dart';
import 'package:titik_mobile/data/demo_seed.dart';
import 'package:titik_mobile/data/models.dart';
import 'package:titik_mobile/features/admin_screens.dart';

import 'helpers.dart';

/// Perangkat yang login sebagai [email] dan boleh mengelola katalog lewat server simulasi.
Future<Rig> _rigAs(String email, {DemoBackend? server}) async {
  final r = await Rig.create(online: true, server: server);
  await r.state.logout();
  await r.state.login(email, 'rahasia123');
  r.state.catalogAdmin = r.server;
  await r.sync.syncNow(force: true);
  AppState.I = r.state;
  return r;
}

void _size(WidgetTester t, double w, double h) {
  t.view.physicalSize = Size(w * 2, h * 2);
  t.view.devicePixelRatio = 2;
  t.platformDispatcher.textScaleFactorTestValue = .55;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}

void main() {
  group('kelola katalog', () {
    test('produk baru sampai ke perangkat lain lewat sinkronisasi', () async {
      final a = await _rigAs('dimas@kopisudut.id');
      final p = await a.state.createProduct(
          sku: 'KOP-010',
          name: 'Kopi tubruk',
          categoryId: 'c1',
          price: 13000,
          initialStock: 20);
      expect(a.state.maybeProduct(p.id)?.name, 'Kopi tubruk');
      expect(a.state.maybeProduct(p.id)?.category, 'Kopi');
      expect(a.state.stock[p.id], 20);

      final b = await Rig.create(server: a.server);
      expect(b.state.maybeProduct(p.id)?.price, 13000);
      expect(b.state.stock[p.id], 20);
    });

    test(
        'ubah harga dan nama tersinkron; transaksi lama tetap pakai harga lama',
        () async {
      final a = await _rigAs('owner@kopisudut.id');
      await a.openShift();
      final b = await Rig.create(server: a.server);
      final before = await a.sell('p2'); // Americano 15.000
      await a.state.updateProduct('p2',
          name: 'Americano besar', categoryId: 'c1', price: 17000);
      expect(a.state.product('p2').price, 17000);

      await b.sync.syncNow(force: true);
      expect(b.state.product('p2').name, 'Americano besar');
      expect(b.state.product('p2').price, 17000);
      expect(before.total, 15000); // snapshot BR-04
    });

    test('nonaktifkan produk menghilangkannya dari kasir, riwayat tetap utuh',
        () async {
      final a = await _rigAs('dimas@kopisudut.id');
      await a.openShift();
      await a.sell('p5');
      final b = await Rig.create(server: a.server);
      expect(b.state.maybeProduct('p5'), isNotNull);

      await a.state.deactivateProduct('p5');
      expect(a.state.maybeProduct('p5'), isNull);
      await b.sync.syncNow(force: true);
      expect(b.state.maybeProduct('p5'), isNull);
      expect(a.state.txns.single.lines.single.name, 'Es teh lemon');
    });

    test('SKU kembar ditolak dengan pesan yang jelas', () async {
      final a = await _rigAs('dimas@kopisudut.id');
      await expectLater(
          a.state.createProduct(
              sku: 'kop-002', name: 'Lain', categoryId: 'c1', price: 1000),
          throwsA(isA<SyncException>().having((e) => e.status, 'status', 409)));
    });

    test('penyesuaian stok: tersinkron ke perangkat lain, riwayat tercatat, negatif ditolak', () async {
      final b = await Rig.create();
      final a = await _rigAs('dimas@kopisudut.id', server: b.server);
      final before = a.state.stock['p2']!;

      final bal = await a.state.adjustStock('p2', -3, 'Rusak');
      expect(bal, before - 3);
      expect(a.state.stock['p2'], before - 3);
      await b.sync.syncNow(force: true);
      expect(b.state.stock['p2'], before - 3);

      await a.state.adjustStock('p2', 10, 'Restock');
      final h = await a.state.stockMovements(productId: 'p2');
      expect(h.map((m) => (m.reason, m.delta)).take(2), [('adjustment', 10), ('adjustment', -3)]);
      expect(h.first.note, 'Restock');
      expect(h.first.by, 'Dimas Prakoso');

      await expectLater(a.state.adjustStock('p2', -1000, 'Salah'),
          throwsA(isA<SyncException>().having((e) => e.status, 'status', 422)));
      await expectLater(
          a.state.adjustStock('p2', 0, 'x'), throwsA(isA<BusinessRuleException>()));
      await expectLater(
          a.state.adjustStock('p2', 1, ' '), throwsA(isA<BusinessRuleException>()));
      expect(a.state.stock['p2'], before + 7, reason: 'penolakan tidak mengubah stok');
    });

    test('kasir tidak boleh menyesuaikan stok', () async {
      final a = await _rigAs('sari@kopisudut.id');
      await expectLater(
          a.state.adjustStock('p1', 1, 'x'), throwsA(isA<BusinessRuleException>()));
      await expectLater(a.state.stockMovements(), throwsA(isA<BusinessRuleException>()));
    });

    test('audit log: retur disetujui dan penyesuaian stok tercatat; kasir ditolak', () async {
      final a = await _rigAs('dimas@kopisudut.id');
      await a.openShift();
      final t = await a.sell('p2', qty: 2);
      await a.state.applyReturn(
          ReturnRequest(txnId: t.id, fullVoid: false, items: {'p2': 1}, reason: 'Salah pesan', amount: 0),
          a.manager);
      await a.sync.syncNow(force: true);
      a.clock.advance(const Duration(minutes: 5));
      await a.state.adjustStock('p2', -2, 'Rusak');

      final log = await a.state.auditLog();
      expect(log.map((r) => r.action), ['stock.adjust', 'return.approve']);
      expect(log.first.actor, 'Dimas Prakoso');
      expect(log.first.detail, '-2 · Rusak');
      expect(log.last.title, 'Retur disetujui');
      expect(log.last.detail, contains('Salah pesan'));
      expect(log.last.entityId, t.uuid);

      final c = await _rigAs('sari@kopisudut.id');
      await expectLater(c.state.auditLog(), throwsA(isA<BusinessRuleException>()));
    });

    test('kasir tidak boleh mengubah katalog', () async {
      final a = await _rigAs('sari@kopisudut.id');
      await expectLater(
          a.state.createProduct(
              sku: 'X-1', name: 'X', categoryId: 'c1', price: 1000),
          throwsA(isA<BusinessRuleException>()));
      await expectLater(a.state.deactivateProduct('p1'),
          throwsA(isA<BusinessRuleException>()));
      expect(a.state.maybeProduct('p1'), isNotNull);
    });

    test(
        'muat ulang halaman: server simulasi mengikuti katalog lokal hasil edit',
        () async {
      final a = await _rigAs('owner@kopisudut.id');
      final p = await a.state.createProduct(
          sku: 'KOP-011',
          name: 'Kopi baru',
          categoryId: 'c1',
          price: 11000,
          initialStock: 5);
      await a.state.updateProduct('p1',
          name: 'Gula aren', categoryId: 'c1', price: 19000);
      await a.state.deactivateProduct('p3');

      final fresh =
          DemoBackend(); // peramban dimuat ulang: server mulai dari katalog awal
      fresh.registerCatalog(a.state.products);
      final ids = fresh.catalog.map((e) => e.id).toSet();
      expect(ids, contains(p.id));
      expect(ids, isNot(contains('p3')));
      expect(fresh.catalog.firstWhere((e) => e.id == 'p1').price, 19000);
    });
  });

  group('layar admin', () {
    Widget host() => const MaterialApp(home: AdminScreen());

    Future<void> seed(Rig r) async {
      final h = generateDemoHistory(
        now: r.state.now(),
        products: r.server.catalog,
        branchId: 'b-dipatiukur',
        cashierId: 'u-sari',
        cashierName: 'Sari Lestari',
        approverId: 'u-dimas',
        approverName: 'Dimas Prakoso',
      );
      await r.state.importDemoHistory(h);
    }

    testWidgets('kasir ditolak', (t) async {
      _size(t, 390, 844);
      await _rigAs('sari@kopisudut.id');
      await t.pumpWidget(host());
      expect(find.text('Khusus manajer dan owner'), findsOneWidget);
    });

    testWidgets(
        'desktop: menu samping, dasbor 7 hari dan 30 hari tanpa overflow',
        (t) async {
      _size(t, 1280, 800);
      final r = await _rigAs('owner@kopisudut.id');
      await seed(r);
      await t.pumpWidget(host());
      await t.pump(const Duration(milliseconds: 50));
      expect(find.byType(NavigationRail), findsOneWidget);
      expect(find.text('Penjualan bersih'), findsOneWidget);
      expect(find.text('PENJUALAN BERSIH PER HARI'), findsOneWidget);

      await t.tap(find.text('30 hari'));
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('PENJUALAN BERSIH PER HARI'), findsOneWidget);
      await t.tap(find.text('Hari ini'));
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('PENJUALAN BERSIH PER HARI'), findsNothing);
      expect(t.takeException(), isNull);
    });

    testWidgets('HP: menu bawah dan 30 hari tanpa overflow', (t) async {
      _size(t, 390, 844);
      final r = await _rigAs('dimas@kopisudut.id');
      await seed(r);
      await t.pumpWidget(host());
      await t.pump(const Duration(milliseconds: 50));
      expect(find.byType(NavigationBar), findsOneWidget);
      await t.tap(find.text('30 hari'));
      await t.pump(const Duration(milliseconds: 50));
      expect(t.takeException(), isNull);
      await t.tap(find.text('Produk'));
      await t.pump(const Duration(milliseconds: 50));
      expect(find.text('Americano'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('tambah produk lewat dialog lalu muncul di daftar', (t) async {
      _size(t, 1280, 800);
      await _rigAs('owner@kopisudut.id');
      await t.pumpWidget(host());
      await t.tap(find.text('Produk'));
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.text('Tambah produk'));
      await t.pumpAndSettle();

      final fields = find.byType(TextField);
      await t.enterText(
          fields.at(1), 'Es kopi susu'); // fields.at(0) = kolom cari
      await t.enterText(fields.at(2), 'KOP-020');
      await t.enterText(fields.at(3), '21000');
      await t.tap(find.text('Simpan'));
      await t.pumpAndSettle();

      expect(find.text('Es kopi susu'), findsOneWidget);
      expect(find.text('Rp21.000'), findsOneWidget);
      expect(AppState.I.bySku('KOP-020'), isNotNull);
      expect(t.takeException(), isNull);
    });

    testWidgets('atur stok lewat dialog: stok berubah dan riwayat tampil', (t) async {
      _size(t, 1280, 800);
      await _rigAs('owner@kopisudut.id');
      final first = AppState.I.search('').first;
      final before = AppState.I.stock[first.id]!;
      await t.pumpWidget(host());
      await t.tap(find.text('Produk'));
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.byTooltip('Atur stok').first);
      await t.pumpAndSettle();
      expect(find.text('Stok sekarang: $before'), findsOneWidget);

      await t.tap(find.text('Simpan penyesuaian'));
      await t.pumpAndSettle();
      expect(find.textContaining('Isi jumlah'), findsOneWidget);

      final fields = find.byType(TextField);
      await t.enterText(fields.at(fields.evaluate().length - 2), '4');
      await t.enterText(fields.last, 'Restock');
      await t.tap(find.text('Simpan penyesuaian'));
      await t.pumpAndSettle();
      expect(AppState.I.stock[first.id], before + 4);
      expect(find.text('Stok sekarang: ${before + 4}'), findsOneWidget);
      expect(find.text('+4'), findsOneWidget);
      expect(find.textContaining('Restock'), findsWidgets);
      expect(t.takeException(), isNull);
    });

    testWidgets('tab Audit menampilkan catatan dan bisa disaring', (t) async {
      _size(t, 1280, 800);
      final r = await _rigAs('owner@kopisudut.id');
      await r.state.adjustStock('p1', 5, 'Restock');
      await t.pumpWidget(host());
      await t.tap(find.text('Audit'));
      await t.pumpAndSettle();
      expect(find.textContaining('Penyesuaian stok'), findsOneWidget);
      expect(find.textContaining('+5 · Restock'), findsOneWidget);
      await t.tap(find.text('Retur & void'));
      await t.pumpAndSettle();
      expect(find.textContaining('Penyesuaian stok'), findsNothing);
      expect(find.text('Belum ada catatan.'), findsOneWidget);
      expect(t.takeException(), isNull);
    });

    testWidgets('dialog menampilkan galat SKU kembar', (t) async {
      _size(t, 1280, 800);
      await _rigAs('owner@kopisudut.id');
      await t.pumpWidget(host());
      await t.tap(find.text('Produk'));
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.text('Tambah produk'));
      await t.pumpAndSettle();
      final fields = find.byType(TextField);
      await t.enterText(fields.at(1), 'Kembar');
      await t.enterText(fields.at(2), 'KOP-001');
      await t.enterText(fields.at(3), '1000');
      await t.tap(find.text('Simpan'));
      await t.pumpAndSettle();
      expect(find.textContaining('sudah dipakai'), findsOneWidget);
    });

    testWidgets(
        'galat dialog tetap terlihat saat layar pendek (keyboard terbuka)',
        (t) async {
      _size(t, 390, 420);
      await _rigAs('owner@kopisudut.id');
      await t.pumpWidget(host());
      await t.tap(find.text('Produk'));
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.text('Tambah produk'));
      await t.pumpAndSettle();
      final fields = find.byType(TextField);
      await t.enterText(fields.at(1), 'Kembar');
      await t.enterText(fields.at(2), 'KOP-001');
      await t.enterText(fields.at(3), '1000');
      await t.tap(find.text('Simpan'));
      await t.pumpAndSettle();
      final msg = find.textContaining('sudah dipakai');
      expect(msg, findsOneWidget);
      final r = t.getRect(msg);
      expect(r.top, greaterThanOrEqualTo(0));
      expect(r.bottom, lessThanOrEqualTo(420));
      expect(t.takeException(), isNull);
    });

    testWidgets('transaksi: daftar, filter metode dan status, rincian',
        (t) async {
      _size(t, 1280, 800);
      final r = await _rigAs('owner@kopisudut.id');
      await seed(r);
      await t.pumpWidget(host());
      await t.tap(find.descendant(
          of: find.byType(NavigationRail), matching: find.text('Transaksi')));
      await t.pump(const Duration(milliseconds: 50));

      final all = AppState.I.txns.length;
      expect(find.textContaining('$all transaksi'), findsOneWidget);
      await t.tap(find.text('Void').first); // filter status
      await t.pump(const Duration(milliseconds: 50));
      expect(find.textContaining('1 transaksi'), findsOneWidget);
      expect(find.text('Void'), findsNWidgets(2)); // chip + lencana baris

      await t.tap(find.text('Semua').last); // reset filter status
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.text('QRIS').first);
      await t.pump(const Duration(milliseconds: 50));
      final qris = AppState.I.txns.where((x) => x.method.name == 'qris').length;
      expect(find.textContaining('$qris transaksi'), findsOneWidget);

      await t.tap(find.textContaining('TRX-').first);
      await t.pumpAndSettle();
      expect(find.text('Subtotal'), findsOneWidget);
      await t.tap(find.text('Tutup'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    });

    testWidgets('transaksi: ekspor CSV memakai cadangan salin di luar web',
        (t) async {
      _size(t, 390, 844);
      final r = await _rigAs('dimas@kopisudut.id');
      await seed(r);
      String? copied;
      t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      await t.pumpWidget(host());
      await t.tap(find.descendant(
          of: find.byType(NavigationBar), matching: find.text('Transaksi')));
      await t.pump(const Duration(milliseconds: 50));
      await t.tap(find.text('Ekspor CSV'));
      await t.pump(const Duration(milliseconds: 100));
      expect(copied, isNotNull);
      expect(copied!, startsWith('Nomor,Waktu'));
      expect(find.textContaining('disalin ke clipboard'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });
}
