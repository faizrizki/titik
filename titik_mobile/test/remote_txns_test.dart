import 'package:flutter_test/flutter_test.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/demo_backend.dart';
import 'package:titik_mobile/data/local_store.dart';
import 'package:titik_mobile/data/models.dart';
import 'package:titik_mobile/data/titik_api_backend.dart';

import 'helpers.dart';

Map<String, dynamic> _remote(String uuid,
    {String status = 'paid', int refunded = 0, List<Map<String, dynamic>> returns = const []}) {
  final t = TitikApiBackend.txnFromApi({
    'id': uuid,
    'number': 'TRX-9$uuid',
    'created_at': '2026-11-23T02:00:00Z',
    'method': 'qris',
    'status': status,
    'discount': 0,
    'tax': 0,
    'paid': 10000,
    'refunded': refunded,
    'cashier_name': 'Kasir Lain',
    'lines': [
      {'product_id': 'p1', 'qty': 2, 'unit_price': 5000, 'name': 'Kopi'}
    ],
    'returns': returns,
  });
  return {...t.toJson(), 'returns': returns};
}

Future<AppState> _manager() async {
  final clock = Clock();
  final srv = DemoBackend(now: clock.now, autoPayAfter: null);
  final s = AppState(store: MemoryStore(), tokens: MemoryTokenStore(), now: clock.now)..auth = srv;
  await s.init();
  await s.login('dimas@kopisudut.id', 'rahasia123');
  return s;
}

void main() {
  test('kasir tidak menarik transaksi; manajer ya', () async {
    final m = await _manager();
    expect(m.canReadAllSales, isTrue);
    final r = await Rig.create();
    expect(r.state.canReadAllSales, isFalse);
  });

  test('transaksi perangkat lain masuk ke daftar, idempoten, dan retur tercatat', () async {
    final m = await _manager();
    final ret = {
      'id': 'ret-1', 'kind': 'return', 'amount': 5000, 'reason': 'salah',
      'created_at': '2026-11-23T03:00:00Z',
      'items': [{'product_id': 'p1', 'qty': 1}]
    };
    final page = ChangePage(items: [
      _remote('u1', status: 'returned', refunded: 5000, returns: [ret])
    ], nextCursor: '5');
    await m.applyChanges(SyncKind.txn, page);
    await m.applyChanges(SyncKind.txn, page);
    expect(m.txns.where((t) => t.uuid == 'u1'), hasLength(1));
    expect(m.refunds.where((r) => r.uuid == 'ret-1'), hasLength(1));
    final t = m.txnByUuid('u1')!;
    expect(t.cashierName, 'Kasir Lain');
    expect(t.refunded, 5000);
    expect(t.returnedQty['p1'], 1);
    expect(m.cursors[SyncKind.txn], '5');
  });

  test('status hanya maju: retur lebih baru menimpa, data lama tidak', () async {
    final m = await _manager();
    await m.applyChanges(SyncKind.txn, ChangePage(items: [_remote('u2')]));
    final ret = {
      'id': 'ret-2', 'kind': 'return', 'amount': 5000, 'reason': '',
      'created_at': '2026-11-23T03:00:00Z',
      'items': [{'product_id': 'p1', 'qty': 1}]
    };
    await m.applyChanges(SyncKind.txn,
        ChangePage(items: [_remote('u2', status: 'returned', refunded: 5000, returns: [ret])]));
    expect(m.txnByUuid('u2')!.refunded, 5000);
    // Tumpang tindih membawa versi lama: tidak boleh mundur.
    await m.applyChanges(SyncKind.txn, ChangePage(items: [_remote('u2')]));
    expect(m.txnByUuid('u2')!.refunded, 5000);
    expect(m.txnByUuid('u2')!.status, TxnStatus.returned);
  });

  test('transaksi lokal yang belum tersinkron tidak ditimpa', () async {
    final r = await Rig.create(online: false);
    await r.openShift();
    final t = await r.sell(r.state.products.first.id);
    expect(t.synced, isFalse);
    final before = t.total;
    await r.state.applyChanges(
        SyncKind.txn, ChangePage(items: [_remote(t.uuid, status: 'voided', refunded: before)]));
    expect(r.state.txnByUuid(t.uuid)!.status, TxnStatus.paid);
    expect(r.state.txnByUuid(t.uuid)!.refunded, 0);
  });
}
