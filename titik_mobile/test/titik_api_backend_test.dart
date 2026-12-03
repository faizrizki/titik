import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/models.dart';
import 'package:titik_mobile/data/titik_api_backend.dart';

void main() {
  final uuidRe = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

  TitikApiBackend api(MockClient c) => TitikApiBackend(
      baseUrl: 'http://10.0.2.2:8080',
      tokens: MemoryTokenStore()..write(const AuthTokens('tok', '')),
      client: c);

  OutboxItem shift(Map<String, dynamic> p) =>
      OutboxItem(seq: 1, id: 's1', type: 'shift', payload: p, createdAt: 0);

  Map<String, dynamic> user() =>
      {'id': 'u', 'name': 'Sari', 'role': 'owner', 'tenant_id': 't', 'branch_id': 'b'};

  test('login memetakan token, user, dan profil usaha', () async {
    final a = api(MockClient((r) async {
      if (r.url.path == '/v1/auth/login') {
        expect(r.url.toString(), 'http://10.0.2.2:8080/v1/auth/login');
        return http.Response(jsonEncode({'access_token': 'jwt', 'user': user()}), 200);
      }
      expect(r.url.path, '/v1/profile');
      expect(r.headers['authorization'], 'Bearer jwt');
      return http.Response(
          jsonEncode({'business_name': 'Kopi Sudut', 'branch_name': 'Dipatiukur', 'tax_bps': 1100}),
          200);
    }));
    final (s, t) = await a.login(' a@b.c ', 'x');
    expect(t.access, 'jwt');
    expect((s.userId, s.tenantId, s.branchId, s.role), ('u', 't', 'b', 'owner'));
    expect((s.businessName, s.branchName, s.taxBps), ('Kopi Sudut', 'Dipatiukur', 1100));
  });

  test('login tetap berhasil dengan nilai bawaan bila /v1/profile gagal', () async {
    final a = api(MockClient((r) async => r.url.path == '/v1/auth/login'
        ? http.Response(jsonEncode({'access_token': 'jwt', 'user': user()}), 200)
        : http.Response('{"error":{"code":"internal","message":"x"}}', 500)));
    final (s, _) = await a.login('a@b.c', 'x');
    expect((s.businessName, s.branchName, s.taxBps), ('titik', 'Cabang', 0));
  });

  test('shift dibuka dan ditutup menjadi dua op dengan op_id UUID berbeda dan stabil', () {
    final open = TitikApiBackend.toOp(shift({'uuid': 'S', 'openingCash': 50000, 'openedAt': 1000}))!;
    final close = TitikApiBackend.toOp(
        shift({'uuid': 'S', 'closingCash': 70000, 'closedAt': 2000, 'openedAt': 1000}))!;
    expect(open['type'], 'shift.open');
    expect(close['type'], 'shift.close');
    expect(open['op_id'], matches(uuidRe));
    expect(open['op_id'], isNot(close['op_id']));
    expect(open['op_id'],
        TitikApiBackend.toOp(shift({'uuid': 'S', 'openedAt': 1, 'openingCash': 0}))!['op_id']);
    expect(open['payload'],
        {'id': 'S', 'opening_cash': 50000, 'opened_at': '1970-01-01T00:00:01.000Z'});
  });

  test('order dipetakan ke transaction.create', () async {
    late Map body;
    final a = api(MockClient((r) async {
      expect(r.headers['authorization'], 'Bearer tok');
      body = jsonDecode(r.body) as Map;
      return http.Response('{"results":[{"op_id":"o","status":"applied","retryable":false}]}', 200);
    }));
    await a.push(OutboxItem(seq: 1, id: 'o', type: 'order', createdAt: 0, payload: {
      'uuid': 'o',
      'number': 'TRX-1',
      'createdAt': '2026-01-01T00:00:00Z',
      'method': 'cash',
      'shiftId': 's',
      'discountTotal': 2300,
      'tax': 1700,
      'paid': 20000,
      'items': [
        // diskon item 10% dari 1 x 18.000 = 1.800
        {
          'productId': 'p',
          'name': 'Kopi',
          'unitPrice': 18000,
          'qty': 1,
          'discount': {'type': 'percent', 'value': 10}
        }
      ],
    }));
    final op = (body['ops'] as List).single as Map;
    expect(op['type'], 'transaction.create');
    expect(op['payload'], {
      'id': 'o',
      'shift_id': 's',
      'number': 'TRX-1',
      'method': 'cash',
      'discount': 2300,
      'tax': 1700,
      'paid': 20000,
      'created_at': '2026-01-01T00:00:00Z',
      'lines': [
        {'product_id': 'p', 'qty': 1, 'unit_price': 18000, 'line_discount': 1800}
      ],
    });
  });

  group('hasil push', () {
    Future<PushResult> run(String result) =>
        api(MockClient((_) async => http.Response('{"results":[$result]}', 200)))
            .push(shift({'uuid': 'S', 'openingCash': 0, 'openedAt': 0}));

    test('duplicate dianggap sukses', () async {
      expect((await run('{"op_id":"x","status":"duplicate","retryable":false}')).duplicate, isTrue);
    });
    test('rejected tidak retryable = permanen', () async {
      await expectLater(
          run('{"op_id":"x","status":"rejected","code":"invalid","message":"salah","retryable":false}'),
          throwsA(isA<SyncException>()
              .having((e) => e.permanent, 'permanent', true)
              .having((e) => e.message, 'm', 'salah')));
    });
    test('shift_missing retryable = sementara', () async {
      await expectLater(
          run('{"op_id":"x","status":"rejected","code":"shift_missing","retryable":true}'),
          throwsA(isA<SyncException>().having((e) => e.permanent, 'permanent', false)));
    });
  });

  test('retur belum didukung: permanen', () async {
    await expectLater(
        api(MockClient((_) async => http.Response('', 500))).push(
            OutboxItem(seq: 1, id: 'r', type: 'refund', payload: const {}, createdAt: 0)),
        throwsA(isA<SyncException>().having((e) => e.permanent, 'permanent', true)));
  });

  test('401 tanpa refresh token = authExpired (data tetap aman di outbox)', () async {
    final a = api(MockClient((_) async =>
        http.Response('{"error":{"code":"unauthorized","message":"token kedaluwarsa"}}', 401)));
    await expectLater(a.changes('stock', null),
        throwsA(isA<SyncException>().having((e) => e.authExpired, 'authExpired', true)));
  });

  test('galat server dibaca dari error.message', () async {
    final a = api(MockClient((_) async =>
        http.Response('{"error":{"code":"invalid","message":"harga negatif"}}', 422)));
    await expectLater(
        a.changes('stock', null),
        throwsA(isA<SyncException>()
            .having((e) => e.permanent, 'permanent', true)
            .having((e) => e.message, 'm', 'harga negatif')));
  });

  test('produk: nonaktif jadi tombstone, kursor = rev', () async {
    final a = api(MockClient((r) async {
      expect(r.url.queryParameters['since_rev'], '3');
      return http.Response(
          jsonEncode({
            'rev': 9,
            'items': [
              {'id': 'p1', 'sku': 'K', 'name': 'Kopi', 'category': 'Minuman', 'price': 18000, 'active': true, 'rev': 8},
              {'id': 'p2', 'sku': 'T', 'name': 'Teh', 'category': 'Minuman', 'price': 9000, 'active': false, 'rev': 9},
            ]
          }),
          200);
    }));
    final p = await a.changes(SyncKind.product, '3');
    expect(p.items.single['id'], 'p1');
    expect(p.deletedIds, ['p2']);
    expect(p.nextCursor, '9');
    expect(p.hasMore, isFalse);
  });

  test('stok: levels menjadi balance per produk; kategori/harga kosong', () async {
    final a = api(MockClient((_) async => http.Response('{"levels":{"p1":12,"p2":0}}', 200)));
    final s = await a.changes(SyncKind.stock, null);
    expect(s.items, [
      {'productId': 'p1', 'balance': 12},
      {'productId': 'p2', 'balance': 0},
    ]);
    expect((await a.changes(SyncKind.category, null)).items, isEmpty);
    expect((await a.changes(SyncKind.price, null)).items, isEmpty);
  });

  group('refresh token', () {
    test('401: ditukar lalu permintaan diulang dengan token baru', () async {
      final store = MemoryTokenStore()..write(const AuthTokens('lama', 'r1'));
      final calls = <String>[];
      final a = TitikApiBackend(
          baseUrl: 'http://x',
          tokens: store,
          client: MockClient((r) async {
            calls.add('${r.url.path} ${r.headers['authorization'] ?? ''}');
            if (r.url.path == '/v1/auth/refresh') {
              expect(jsonDecode(r.body), {'refresh_token': 'r1'});
              return http.Response('{"access_token":"baru","refresh_token":"r2"}', 200);
            }
            if (r.headers['authorization'] == 'Bearer lama') return http.Response('{}', 401);
            return http.Response('{"levels":{}}', 200);
          }));
      await a.changes(SyncKind.stock, null);
      final t = (await store.read())!;
      expect((t.access, t.refresh), ('baru', 'r2'));
      expect(calls.last, '/v1/stock Bearer baru');
    });

    test('permintaan serentak berbagi satu panggilan refresh (token sekali pakai)', () async {
      final store = MemoryTokenStore()..write(const AuthTokens('lama', 'r1'));
      var refreshes = 0;
      final a = TitikApiBackend(
          baseUrl: 'http://x',
          tokens: store,
          client: MockClient((r) async {
            if (r.url.path == '/v1/auth/refresh') {
              refreshes++;
              await Future<void>.delayed(const Duration(milliseconds: 20));
              return http.Response('{"access_token":"baru","refresh_token":"r2"}', 200);
            }
            if (r.headers['authorization'] == 'Bearer lama') return http.Response('{}', 401);
            return http.Response('{"levels":{}}', 200);
          }));
      await Future.wait([a.changes(SyncKind.stock, null), a.changes(SyncKind.stock, null)]);
      expect(refreshes, 1);
    });

    test('refresh ditolak = authExpired; jaringan putus saat refresh = sementara', () async {
      TitikApiBackend mk(MockClient c) => TitikApiBackend(
          baseUrl: 'http://x',
          tokens: MemoryTokenStore()..write(const AuthTokens('lama', 'r1')),
          client: c);
      final rejected = mk(MockClient((r) async => r.url.path == '/v1/auth/refresh'
          ? http.Response('{"error":{"code":"invalid_refresh","message":"sesi berakhir"}}', 401)
          : http.Response('{}', 401)));
      await expectLater(rejected.changes(SyncKind.stock, null),
          throwsA(isA<SyncException>().having((e) => e.authExpired, 'authExpired', true)));

      final offline = mk(MockClient((r) async => r.url.path == '/v1/auth/refresh'
          ? throw http.ClientException('putus')
          : http.Response('{}', 401)));
      await expectLater(
          offline.changes(SyncKind.stock, null),
          throwsA(isA<SyncException>()
              .having((e) => e.authExpired, 'authExpired', false)
              .having((e) => e.permanent, 'permanent', false)));
    });

    test('logout mencabut refresh token di server', () async {
      String? sent;
      final a = api(MockClient((r) async {
        expect(r.url.path, '/v1/auth/logout');
        sent = (jsonDecode(r.body) as Map)['refresh_token'] as String;
        return http.Response('', 204);
      }));
      await a.logout('r9');
      expect(sent, 'r9');
    });
  });

  group('kelola katalog', () {
    test('createProduct mengirim POST /v1/products dengan kategori berupa nama', () async {
      final a = api(MockClient((r) async {
        expect((r.method, r.url.path), ('POST', '/v1/products'));
        expect(r.headers['authorization'], 'Bearer tok');
        expect(jsonDecode(r.body), {
          'sku': 'KOP-9',
          'name': 'Kopi',
          'category': 'Kopi',
          'price': 12000,
          'initial_stock': 7,
        });
        return http.Response(
            jsonEncode({
              'id': 'p-1', 'sku': 'KOP-9', 'name': 'Kopi', 'category': 'Kopi',
              'price': 12000, 'active': true, 'rev': 5
            }),
            201);
      }));
      final p = await a.createProduct(
          sku: ' KOP-9 ', name: ' Kopi ', categoryId: '', categoryName: 'Kopi', price: 12000,
          initialStock: 7);
      expect((p.id, p.sku, p.category, p.price), ('p-1', 'KOP-9', 'Kopi', 12000));
    });

    test('updateProduct dan deactivateProduct memakai PATCH /v1/products/{id}', () async {
      final bodies = <Map>[];
      final a = api(MockClient((r) async {
        expect((r.method, r.url.path), ('PATCH', '/v1/products/p-1'));
        bodies.add(jsonDecode(r.body) as Map);
        return http.Response(
            jsonEncode({
              'id': 'p-1', 'sku': 'KOP-9', 'name': 'Baru', 'category': 'Kopi',
              'price': 13000, 'active': bodies.last['active'] != false, 'rev': 6
            }),
            200);
      }));
      final p = await a.updateProduct('p-1',
          name: 'Baru', categoryId: '', categoryName: 'Kopi', price: 13000);
      expect((p.name, p.price), ('Baru', 13000));
      await a.deactivateProduct('p-1');
      expect(bodies[0], {'name': 'Baru', 'category': 'Kopi', 'price': 13000});
      expect(bodies[1], {'active': false});
    });

    test('403 dari server menjadi galat permanen dengan pesan server', () async {
      final a = api(MockClient((r) async => http.Response(
          jsonEncode({'error': {'code': 'forbidden', 'message': 'hanya owner/manajer'}}), 403)));
      await expectLater(
          a.createProduct(sku: 'X', name: 'X', categoryId: '', categoryName: '', price: 1),
          throwsA(isA<SyncException>()
              .having((e) => e.permanent, 'permanent', true)
              .having((e) => e.message, 'message', 'hanya owner/manajer')));
    });
  });

  group('transaksi semua perangkat (since_rev)', () {
    Map<String, dynamic> apiTxn({List<Map<String, dynamic>> returns = const [], String status = 'paid', int refunded = 0}) => {
          'id': 'aaaaaaaa-0000-4000-8000-000000000001',
          'number': 'TRX-0007',
          'created_at': '2026-11-23T02:00:00Z',
          'method': 'cash',
          'status': status,
          'discount': 3000,
          'tax': 1000,
          'paid': 20000,
          'refunded': refunded,
          'cashier_name': 'Sari',
          'lines': [
            {'product_id': 'p1', 'qty': 2, 'unit_price': 5000, 'line_discount': 1000, 'name': 'Kopi'},
            {'product_id': 'p2', 'qty': 1, 'unit_price': 4000},
          ],
          'returns': returns,
        };

    test('txnFromApi menyusun ulang subtotal, diskon, pajak, dan total', () {
      final t = TitikApiBackend.txnFromApi(apiTxn());
      expect(t.id, 'TRX-0007');
      expect(t.cashierName, 'Sari');
      expect(t.totals.subtotal, 14000);
      expect(t.totals.itemDiscount, 1000);
      expect(t.totals.txnDiscount, 2000);
      expect(t.totals.tax, 1000);
      expect(t.total, 12000);
      expect(t.lines.map((l) => l.name), ['Kopi', 'Produk']);
      expect(t.synced, isTrue);
    });

    test('txnFromApi menghitung jumlah retur per produk', () {
      final t = TitikApiBackend.txnFromApi(apiTxn(status: 'returned', refunded: 5000, returns: [
        {
          'id': 'r1', 'kind': 'return', 'amount': 5000, 'reason': 'x',
          'created_at': '2026-11-23T03:00:00Z',
          'items': [{'product_id': 'p1', 'qty': 1}]
        }
      ]));
      expect(t.status, TxnStatus.returned);
      expect(t.refunded, 5000);
      expect(t.returnedQty['p1'], 1);
    });

    test('changes(txn) meminta since_rev mundur 50 dan kursor maju ke rev server', () async {
      late Uri seen;
      final a = api(MockClient((r) async {
        seen = r.url;
        return http.Response(jsonEncode({'items': [apiTxn()], 'rev': 140, 'has_more': true}), 200);
      }));
      final page = await a.changes(SyncKind.txn, '120', limit: 400);
      expect(seen.path, '/v1/transactions');
      expect(seen.queryParameters, {'since_rev': '70', 'limit': '400'});
      expect(page.nextCursor, '140');
      expect(page.hasMore, isTrue);
      expect(page.items.single['uuid'], 'aaaaaaaa-0000-4000-8000-000000000001');
    });

    test('changes(txn) tanpa kursor mulai dari 0 dan tidak memajukan kursor bila rev tidak naik', () async {
      late Uri seen;
      final a = api(MockClient((r) async {
        seen = r.url;
        return http.Response(jsonEncode({'items': [], 'rev': 0, 'has_more': false}), 200);
      }));
      final page = await a.changes(SyncKind.txn, null);
      expect(seen.queryParameters['since_rev'], '0');
      expect(page.nextCursor, isNull);
    });
  });

  group('stok manual', () {
    test('adjustStock mengirim POST /v1/stock/adjustments dan mengembalikan saldo', () async {
      late http.Request seen;
      final a = api(MockClient((r) async {
        seen = r;
        return http.Response(jsonEncode({'product_id': 'p', 'balance': 7}), 200);
      }));
      expect(await a.adjustStock('p', -3, ' Rusak '), 7);
      expect(seen.method, 'POST');
      expect(seen.url.path, '/v1/stock/adjustments');
      expect(jsonDecode(seen.body), {'product_id': 'p', 'delta': -3, 'note': 'Rusak'});
    });

    test('stockMovements memetakan riwayat dan meneruskan filter', () async {
      late Uri seen;
      final a = api(MockClient((r) async {
        seen = r.url;
        return http.Response(
            jsonEncode({
              'items': [
                {
                  'id': '9', 'product_id': 'p', 'delta': -3, 'reason': 'adjustment',
                  'note': 'Rusak', 'by': 'Dimas', 'created_at': '2026-11-23T02:00:00Z'
                },
                {'id': '8', 'product_id': 'p', 'delta': 5, 'reason': 'opening',
                 'created_at': '2026-11-22T02:00:00Z'},
              ]
            }),
            200);
      }));
      final h = await a.stockMovements(productId: 'p', limit: 30);
      expect(seen.queryParameters, {'product_id': 'p', 'limit': '30'});
      expect(h.map((m) => m.reasonLabel), ['Penyesuaian', 'Stok awal']);
      expect((h.first.delta, h.first.note, h.first.by), (-3, 'Rusak', 'Dimas'));
    });

    test('422 saldo negatif menjadi galat permanen dengan pesan server', () async {
      final a = api(MockClient((r) async => http.Response(
          jsonEncode({'error': {'code': 'invalid', 'message': 'stok tidak boleh negatif'}}), 422)));
      await expectLater(
          a.adjustStock('p', -99, 'x'),
          throwsA(isA<SyncException>()
              .having((e) => e.permanent, 'permanent', true)
              .having((e) => e.message, 'message', contains('negatif'))));
    });
  });

  test('auditLog memetakan retur dan penyesuaian stok menjadi baris yang bisa dibaca', () async {
    late Uri seen;
    final a = api(MockClient((r) async {
      seen = r.url;
      return http.Response(
          jsonEncode({
            'items': [
              {
                'id': '2', 'actor': 'Dimas', 'action': 'stock.adjust', 'entity': 'product',
                'entity_id': 'p1', 'created_at': '2026-11-23T04:00:00Z',
                'meta': {'delta': -2, 'note': 'Rusak', 'balance': 8}
              },
              {
                'id': '1', 'actor': 'Dimas', 'action': 'return.approve', 'entity': 'transaction',
                'entity_id': 't1', 'created_at': '2026-11-23T03:00:00Z',
                'meta': {'kind': 'void', 'amount': 15000, 'reason': 'Salah input'}
              },
            ]
          }),
          200);
    }));
    final rows = await a.auditLog(limit: 50);
    expect(seen.path, '/v1/audit');
    expect(seen.queryParameters, {'limit': '50'});
    expect(rows.first.title, 'Penyesuaian stok');
    expect(rows.first.detail, '-2 · Rusak · saldo 8');
    expect(rows.last.title, 'Void disetujui');
    expect(rows.last.detail, 'Rp15.000 · Salah input');
    expect(rows.last.entityId, 't1');
  });
}
