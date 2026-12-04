import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/features/auth_screens.dart';
import 'package:titik_mobile/features/payment_screens.dart';
import 'package:titik_mobile/features/profile_screens.dart';

import 'helpers.dart';

void _phone(WidgetTester t) {
  t.view.physicalSize = const Size(390 * 3, 844 * 3);
  t.view.devicePixelRatio = 3;
  t.platformDispatcher.textScaleFactorTestValue = .55;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}


void main() {
  testWidgets('kolom uang memakai pemisah ribuan: kas awal, uang diterima, kas akhir', (tester) async {
    _phone(tester);
    final r = await Rig.create(online: false);
    AppState.I = r.state;

    await tester.pumpWidget(const MaterialApp(home: OpenShiftScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    final cash = find.byType(TextField).first;
    expect(tester.widget<TextField>(cash).controller!.text, '200.000');
    await tester.enterText(cash, '1500000');
    expect(tester.widget<TextField>(cash).controller!.text, '1.500.000');

    await r.openShift(200000);
    await tester.pumpWidget(const MaterialApp(home: CloseShiftScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    final phys = find.byType(TextField).first;
    await tester.enterText(phys, '250000');
    expect(tester.widget<TextField>(phys).controller!.text, '250.000');

    r.state.add('p1', 2);
    await tester.pumpWidget(const MaterialApp(home: PaymentScreen()));
    await tester.pump(const Duration(milliseconds: 50));
    final recv = find.byType(TextField).first;
    await tester.enterText(recv, '100000');
    expect(tester.widget<TextField>(recv).controller!.text, '100.000');
    expect(tester.takeException(), isNull);
  });
}
