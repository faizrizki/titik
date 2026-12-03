import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';

import 'helpers.dart';

void main() {
  final fmt = RegExp(r'^TRX-[A-Z2-9]{3}-\d{4}$');

  test('dua perangkat menjual offline: nomor TRX tidak kembar', () async {
    final a = await Rig.create(online: false);
    final b = await Rig.create(online: false, server: a.server);
    await a.openShift();
    await b.openShift();
    final ta = await a.sell('p1');
    final tb = await b.sell('p1');
    expect(ta.id, matches(fmt));
    expect(tb.id, matches(fmt));
    expect(ta.id.endsWith('-0001'), isTrue);
    expect(tb.id.endsWith('-0001'), isTrue);
    expect(ta.id, isNot(tb.id), reason: 'kode perangkat berbeda');
  });

  test('kode perangkat tetap setelah aplikasi dibuka ulang dan urutan berlanjut', () async {
    final a = await Rig.create(online: false);
    await a.openShift();
    final t1 = await a.sell('p1');
    await a.restart();
    final t2 = await a.sell('p2');
    expect(t1.id.substring(0, 8), t2.id.substring(0, 8));
    expect(t2.id.endsWith('-0002'), isTrue);
  });

  test('mode demo (satu perangkat) tetap memakai TRX-0001 tanpa kode', () async {
    AppState.demoMode = true;
    addTearDown(() => AppState.demoMode = false);
    final a = await Rig.create(online: false);
    await a.openShift();
    final t = await a.sell('p1');
    expect(t.id, 'TRX-0001');
  });
}
