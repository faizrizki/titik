import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/demo_seed.dart';
import 'package:titik_mobile/features/profile_screens.dart';
import 'package:titik_mobile/features/report_screens.dart';

import 'helpers.dart';

Widget _host(Widget w) => MaterialApp(home: w);

void _phone(WidgetTester t) {
  t.view.physicalSize = const Size(390 * 3, 844 * 3);
  t.view.devicePixelRatio = 3;
  t.platformDispatcher.textScaleFactorTestValue = .55;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}

/// Perangkat demo yang sudah berisi riwayat contoh dan login sebagai [email].
Future<Rig> _rigAs(String email) async {
  final r = await Rig.create(online: false);
  await r.state.logout();
  await r.state.login(email, 'rahasia123');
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
  AppState.I = r.state;
  return r;
}

void main() {
  testWidgets('kasir tidak boleh melihat ringkasan, dan menu tidak ditampilkan', (tester) async {
    _phone(tester);
    await _rigAs('sari@kopisudut.id');
    await tester.pumpWidget(_host(const ReportScreen()));
    expect(find.text('Khusus manajer dan owner'), findsOneWidget);
    expect(find.text('Penjualan bersih'), findsNothing);

    await tester.pumpWidget(_host(const ProfileScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Ringkasan penjualan'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manajer: hanya hari ini, tanpa pemilih 7 hari', (tester) async {
    _phone(tester);
    await _rigAs('dimas@kopisudut.id');
    await tester.pumpWidget(_host(const ReportScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Penjualan bersih'), findsOneWidget);
    expect(find.text('Produk terlaris'.toUpperCase()), findsOneWidget);
    expect(find.text('7 hari'), findsNothing);
    expect(find.textContaining('khusus owner'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(_host(const ProfileScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Ringkasan penjualan'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('owner: bisa pindah ke 7 hari dan melihat grafik harian', (tester) async {
    _phone(tester);
    await _rigAs('owner@kopisudut.id');
    await tester.pumpWidget(_host(const ReportScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('7 hari'), findsOneWidget);
    expect(find.text('PENJUALAN BERSIH PER HARI'), findsNothing);

    await tester.tap(find.text('7 hari'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('PENJUALAN BERSIH PER HARI'), findsOneWidget);
    expect(find.textContaining('Owner melihat hingga 7 hari'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Bagikan sebagai PDF'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Bagikan sebagai PDF'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
