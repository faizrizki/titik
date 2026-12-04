import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/pricing.dart';
import 'backend.dart';
import 'models.dart';

/// Klien untuk `titik_api` (Go). Menerjemahkan model aplikasi (outbox, kursor
/// per jenis data) ke kontrak server di `titik_api/openapi/openapi.yaml`:
///
///   POST /v1/auth/login           -> access_token + refresh_token
///   POST /v1/auth/refresh|logout  -> rotasi / pencabutan refresh token
///   GET  /v1/profile              -> nama usaha, cabang, pajak
///   POST /v1/sync/push {ops[]}    <- outbox: shift -> shift.open|shift.close,
///                                    order -> transaction.create
///   GET  /v1/products?since_rev=  -> katalog (delta, kursor = rev)
///   GET  /v1/stock                -> saldo stok cabang (snapshot penuh)
///
/// Retur: POST /v1/transactions/{id}/returns (online; PIN diverifikasi server).
/// Profil: GET /v1/profile (nama usaha, cabang, pajak) saat login.
/// Belum didukung server: QRIS.
class TitikApiBackend
    implements SyncApi, AuthApi, PaymentGateway, ReturnApi, CatalogAdminApi, TeamApi, AccountApi {
  TitikApiBackend({required this.baseUrl, required this.tokens, http.Client? client})
      : _c = client ?? http.Client();

  final String baseUrl;
  final TokenStore tokens;
  final http.Client _c;
  static const _timeout = Duration(seconds: 20);

  Uri _u(String path, [Map<String, String>? q]) {
    final base = Uri.parse(baseUrl);
    final prefix = base.path.endsWith('/') ? base.path.substring(0, base.path.length - 1) : base.path;
    return base.replace(path: '$prefix$path', queryParameters: q);
  }

  /// 5xx/408/429 sementara (diulang); 4xx lain permanen; 401 = sesi berakhir
  /// (sementara: data tetap aman di outbox sampai pengguna masuk lagi).
  SyncException _fail(http.Response r) {
    var msg = 'HTTP ${r.statusCode}';
    try {
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      final e = j is Map ? j['error'] : null;
      if (e is Map && e['message'] != null) {
        msg = '${e['message']}';
      } else if (e is String) {
        msg = e;
      }
    } catch (_) {}
    if (r.statusCode == 401) {
      return SyncException(msg, status: 401, authExpired: true);
    }
    final transient = r.statusCode >= 500 || r.statusCode == 408 || r.statusCode == 429;
    return SyncException(msg, permanent: !transient, status: r.statusCode);
  }

  Future<http.Response> _once(Future<http.Response> Function(Map<String, String> h) f,
      {required bool auth}) async {
    final h = {'content-type': 'application/json'};
    if (auth) {
      final t = await tokens.read();
      if (t == null) {
        throw const SyncException('Sesi berakhir. Masuk kembali.', status: 401, authExpired: true);
      }
      h['authorization'] = 'Bearer ${t.access}';
    }
    final http.Response r;
    try {
      r = await f(h).timeout(_timeout);
    } on SocketException {
      throw const SyncException('Tidak ada koneksi');
    } on TimeoutException {
      throw const SyncException('Server tidak merespons');
    } on http.ClientException {
      throw const SyncException('Tidak ada koneksi');
    }
    if (r.statusCode >= 200 && r.statusCode < 300) return r;
    throw _fail(r);
  }

  Future<AuthTokens>? _refreshing;

  /// Menyegarkan token; permintaan serentak berbagi satu panggilan karena
  /// refresh token sekali pakai (pemakaian ganda dianggap pencurian oleh server).
  Future<AuthTokens> _renew() {
    return _refreshing ??= () async {
      try {
        final t = await tokens.read();
        if (t == null || t.refresh.isEmpty) {
          throw const SyncException('Sesi berakhir. Masuk kembali.',
              status: 401, authExpired: true);
        }
        final n = await refresh(t.refresh);
        await tokens.write(n);
        return n;
      } finally {
        _refreshing = null;
      }
    }();
  }

  Future<http.Response> _send(Future<http.Response> Function(Map<String, String> h) f,
      {bool auth = true}) async {
    try {
      return await _once(f, auth: auth);
    } on SyncException catch (e) {
      if (!auth || !e.authExpired) rethrow;
      // access token kedaluwarsa: tukar refresh token lalu ulangi sekali.
      await _renew(); // gagal 401 = sesi benar-benar berakhir; galat jaringan = sementara
      return _once(f, auth: auth);
    }
  }

  Map<String, dynamic> _json(http.Response r) =>
      jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;

  // ---------- auth ----------

  @override
  Future<(Session, AuthTokens)> login(String email, String password) async {
    final r = await _send(
        (h) => _c.post(_u('/v1/auth/login'),
            headers: h, body: jsonEncode({'email': email.trim(), 'password': password})),
        auth: false);
    final j = _json(r);
    final u = (j['user'] as Map).cast<String, dynamic>();
    final tok = AuthTokens(j['access_token'] as String, (j['refresh_token'] as String?) ?? '');
    // Profil usaha/cabang. Token belum tersimpan, jadi dikirim langsung.
    var business = 'titik', branch = 'Cabang';
    var taxBps = 0;
    try {
      final pr = await _send(
          (h) => _c.get(_u('/v1/profile'),
              headers: {...h, 'authorization': 'Bearer ${tok.access}'}),
          auth: false);
      final pj = _json(pr);
      business = (pj['business_name'] as String?) ?? business;
      branch = (pj['branch_name'] as String?) ?? branch;
      taxBps = (pj['tax_bps'] as num?)?.toInt() ?? 0;
    } on SyncException {
      // Server lama tanpa /v1/profile atau gangguan sesaat: login tetap berhasil.
    }
    final sess = Session(
      userId: u['id'] as String,
      name: u['name'] as String,
      role: u['role'] as String,
      tenantId: u['tenant_id'] as String,
      branchId: u['branch_id'] as String,
      businessName: business,
      branchName: branch,
      taxBps: taxBps,
      approvers: const [], // PIN manajer diverifikasi di server, bukan di perangkat
      mustChangePassword: u['must_change_password'] == true,
    );
    return (sess, tok);
  }

  @override
  Future<AuthTokens> refresh(String refreshToken) async {
    final r = await _once(
        (h) => _c.post(_u('/v1/auth/refresh'),
            headers: h, body: jsonEncode({'refresh_token': refreshToken})),
        auth: false);
    final j = _json(r);
    return AuthTokens(j['access_token'] as String, j['refresh_token'] as String);
  }

  @override
  Future<void> logout(String refreshToken) async {
    if (refreshToken.isEmpty) return;
    try {
      await _once(
          (h) => _c.post(_u('/v1/auth/logout'),
              headers: h, body: jsonEncode({'refresh_token': refreshToken})),
          auth: false);
    } on SyncException {
      // Pencabutan di server best-effort; token lokal tetap dihapus.
    }
  }

  // ---------- push ----------

  /// Terjemahan satu item outbox ke operasi server; null = tidak didukung.
  static Map<String, dynamic>? toOp(OutboxItem item) {
    final p = item.payload;
    switch (item.type) {
      case 'shift':
        final closed = p['closedAt'] != null;
        return {
          'op_id': _opId(item, closed ? 'close' : 'open'),
          'type': closed ? 'shift.close' : 'shift.open',
          'payload': closed
              ? {
                  'id': p['uuid'],
                  'closing_cash': p['closingCash'],
                  'closed_at': _iso(p['closedAt']),
                }
              : {
                  'id': p['uuid'],
                  'opening_cash': p['openingCash'],
                  'opened_at': _iso(p['openedAt']),
                },
        };
      case 'order':
        return {
          'op_id': item.id,
          'type': 'transaction.create',
          'payload': {
            'id': p['uuid'],
            'shift_id': p['shiftId'],
            'number': p['number'],
            'method': p['method'],
            'discount': p['discountTotal'], // total: diskon item + diskon transaksi
            'tax': p['tax'] ?? 0,
            'paid': p['paid'],
            'created_at': p['createdAt'],
            'lines': [
              for (final l in (p['items'] as List).cast<Map>())
                {
                  'product_id': l['productId'],
                  'qty': l['qty'],
                  'unit_price': l['unitPrice'],
                  // Server butuh diskon item per baris agar retur dihitung proporsional
                  // persis seperti di aplikasi.
                  'line_discount': PriceLine(
                    (l['unitPrice'] as num).toInt(),
                    (l['qty'] as num).toInt(),
                    Discount.fromJson((l['discount'] as Map?)?.cast<String, dynamic>()),
                  ).discountAmount,
                }
            ],
          },
        };
    }
    return null;
  }

  /// Shift dikirim dua kali (buka, tutup) dengan UUID entitas yang sama; op_id
  /// harus unik per operasi tetapi stabil saat dikirim ulang.
  static String _opId(OutboxItem item, String suffix) => _uuidFrom('${item.id}:$suffix');

  /// UUID deterministik dari teks (bentuk v4 valid) agar op_id stabil.
  static String _uuidFrom(String s) {
    final b = md5.convert(utf8.encode(s)).bytes.toList();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final x = b.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
    return '${x.substring(0, 8)}-${x.substring(8, 12)}-${x.substring(12, 16)}-'
        '${x.substring(16, 20)}-${x.substring(20)}';
  }

  static String _iso(Object? ms) =>
      DateTime.fromMillisecondsSinceEpoch((ms as num).toInt(), isUtc: true).toIso8601String();

  @override
  Future<PushResult> push(OutboxItem item) async {
    final op = toOp(item);
    if (op == null) {
      throw SyncException('Jenis data "${item.type}" belum didukung server', permanent: true);
    }
    final r = await _send((h) => _c.post(_u('/v1/sync/push'),
        headers: h, body: jsonEncode({'ops': [op]})));
    final results = (_json(r)['results'] as List).cast<Map>();
    if (results.isEmpty) throw const SyncException('Respons server kosong');
    final res = results.first;
    final msg = (res['message'] as String?) ?? (res['code'] as String?) ?? 'ditolak server';
    switch (res['status']) {
      case 'applied':
        return const PushResult();
      case 'duplicate':
        return const PushResult(duplicate: true);
      default: // rejected | error
        throw SyncException(msg, permanent: res['retryable'] != true);
    }
  }

  // ---------- pull ----------

  @override
  Future<ChangePage> changes(String kind, String? cursor, {int limit = 200}) async {
    switch (kind) {
      case SyncKind.product:
        final since = int.tryParse(cursor ?? '') ?? 0;
        final r = await _send(
            (h) => _c.get(_u('/v1/products', {'since_rev': '$since'}), headers: h));
        final j = _json(r);
        final items = <Map<String, dynamic>>[];
        final deleted = <String>[];
        for (final e in (j['items'] as List).cast<Map>()) {
          final p = e.cast<String, dynamic>();
          if (p['active'] == false) {
            deleted.add(p['id'] as String); // nonaktif = hilang dari katalog kasir
          } else {
            items.add({
              'id': p['id'],
              'sku': p['sku'],
              'name': p['name'],
              'category': p['category'],
              'price': p['price'],
            });
          }
        }
        final rev = (j['rev'] as num).toInt();
        return ChangePage(
            items: items,
            deletedIds: deleted,
            nextCursor: rev > since ? '$rev' : null,
            hasMore: false);
      case SyncKind.stock:
        // Server hanya menyediakan snapshot penuh, bukan delta.
        final r = await _send((h) => _c.get(_u('/v1/stock'), headers: h));
        final lv = ((_json(r)['levels'] as Map?) ?? const {}).cast<String, dynamic>();
        return ChangePage(items: [
          for (final e in lv.entries) {'productId': e.key, 'balance': (e.value as num).toInt()}
        ]);
      case SyncKind.txn:
        // Mundur beberapa rev: transaksi bisa commit tidak berurutan di server, dan
        // penerapan di klien idempoten per uuid, jadi tumpang tindih aman.
        final cur = int.tryParse(cursor ?? '') ?? 0;
        final back = limit ~/ 4 < txnOverlap ? limit ~/ 4 : txnOverlap;
        final since = cur > back ? cur - back : 0;
        final r = await _send((h) => _c.get(
            _u('/v1/transactions', {'since_rev': '$since', 'limit': '$limit'}),
            headers: h));
        final j = _json(r);
        final rev = (j['rev'] as num).toInt();
        return ChangePage(
            items: [
              for (final e in (j['items'] as List).cast<Map>())
                {
                  ...txnFromApi(e.cast<String, dynamic>()).toJson(),
                  'returns': e['returns'] ?? const [], // dipakai AppState untuk catatan Refund
                }
            ],
            nextCursor: rev > cur ? '$rev' : null,
            hasMore: j['has_more'] == true);
      default:
        // Kategori ikut di dalam produk; harga ikut di dalam produk.
        return const ChangePage();
    }
  }

  /// Jumlah rev yang diulang tiap tarikan transaksi (lihat [changes]).
  static const txnOverlap = 50;

  /// Transaksi dari server (GET /v1/transactions?since_rev=) menjadi [Txn] lokal.
  /// Server tidak menyimpan nama produk per baris di tabel transaksi; nama diambil
  /// dari katalog saat dibaca. Daftar retur dipakai [AppState] untuk catatan Refund.
  static Txn txnFromApi(Map<String, dynamic> j) {
    final lines = <TxnLine>[];
    var subtotal = 0, itemDiscount = 0;
    for (final e in ((j['lines'] as List?) ?? const []).cast<Map>()) {
      final qty = (e['qty'] as num).toInt();
      final unit = (e['unit_price'] as num).toInt();
      final disc = ((e['line_discount'] as num?) ?? 0).toInt();
      subtotal += qty * unit;
      itemDiscount += disc;
      lines.add(TxnLine(
        productId: e['product_id'] as String,
        name: (e['name'] as String?) ?? 'Produk',
        unitPrice: unit,
        qty: qty,
        discount: disc > 0 ? Discount.amount(disc) : const Discount.none(),
      ));
    }
    final discountTotal = ((j['discount'] as num?) ?? 0).toInt();
    final txnDiscount = discountTotal > itemDiscount ? discountTotal - itemDiscount : 0;
    final tax = ((j['tax'] as num?) ?? 0).toInt();
    final base = subtotal - itemDiscount - txnDiscount;
    final returned = <String, int>{};
    for (final r in ((j['returns'] as List?) ?? const []).cast<Map>()) {
      for (final it in ((r['items'] as List?) ?? const []).cast<Map>()) {
        final id = it['product_id'] as String;
        returned[id] = (returned[id] ?? 0) + (it['qty'] as num).toInt();
      }
    }
    return Txn(
      uuid: j['id'] as String,
      id: (j['number'] as String?) ?? (j['id'] as String),
      time: DateTime.parse(j['created_at'] as String).toLocal(),
      method: j['method'] == 'qris' ? PayMethod.qris : PayMethod.cash,
      lines: lines,
      totals: Totals(
          subtotal: subtotal,
          itemDiscount: itemDiscount,
          txnDiscount: txnDiscount,
          taxBase: base,
          tax: tax,
          total: base + tax),
      paid: ((j['paid'] as num?) ?? 0).toInt(),
      txnDiscount: txnDiscount > 0 ? Discount.amount(txnDiscount) : const Discount.none(),
      status: TxnStatus.values.byName((j['status'] as String?) ?? 'paid'),
      syncState: SyncState.synced,
      refunded: ((j['refunded'] as num?) ?? 0).toInt(),
      shiftId: (j['shift_id'] as String?) ?? '',
      cashierName: (j['cashier_name'] as String?) ?? '',
      branchId: (j['branch_id'] as String?) ?? '',
      returnedQty: returned,
    );
  }

  // ---------- kelola katalog ----------

  Product _productOf(Map<String, dynamic> j) => Product(
        id: j['id'] as String,
        sku: (j['sku'] as String?) ?? '',
        name: j['name'] as String,
        category: (j['category'] as String?) ?? '',
        price: (j['price'] as num).toInt(),
      );

  @override
  Future<Product> createProduct({
    required String sku,
    required String name,
    required String categoryId,
    required String categoryName,
    required int price,
    int initialStock = 0,
  }) async {
    final r = await _send((h) => _c.post(_u('/v1/products'),
        headers: h,
        body: jsonEncode({
          'sku': sku.trim(),
          'name': name.trim(),
          'category': categoryName,
          'price': price,
          'initial_stock': initialStock,
        })));
    return _productOf(_json(r));
  }

  @override
  Future<Product> updateProduct(
    String id, {
    required String name,
    required String categoryId,
    required String categoryName,
    required int price,
  }) async {
    final r = await _send((h) => _c.patch(_u('/v1/products/$id'),
        headers: h,
        body: jsonEncode({'name': name.trim(), 'category': categoryName, 'price': price})));
    return _productOf(_json(r));
  }

  @override
  Future<void> deactivateProduct(String id) async {
    await _send((h) => _c.patch(_u('/v1/products/$id'),
        headers: h, body: jsonEncode({'active': false})));
  }

  @override
  Future<int> adjustStock(String productId, int delta, String note) async {
    final r = await _send((h) => _c.post(_u('/v1/stock/adjustments'),
        headers: h,
        body: jsonEncode({'product_id': productId, 'delta': delta, 'note': note.trim()})));
    return (_json(r)['balance'] as num).toInt();
  }

  @override
  Future<List<StockMove>> stockMovements({String? productId, int limit = 100}) async {
    final r = await _send((h) => _c.get(
        _u('/v1/stock/movements', {
          if (productId != null && productId.isNotEmpty) 'product_id': productId,
          'limit': '$limit',
        }),
        headers: h));
    return [
      for (final e in (_json(r)['items'] as List).cast<Map>())
        StockMove.fromApi(e.cast<String, dynamic>())
    ];
  }

  @override
  Future<List<AuditRow>> auditLog({int limit = 100}) async {
    final r = await _send((h) => _c.get(_u('/v1/audit', {'limit': '$limit'}), headers: h));
    return [
      for (final e in (_json(r)['items'] as List).cast<Map>())
        AuditRow.fromApi(e.cast<String, dynamic>())
    ];
  }

  // ---------- tim & akun ----------

  @override
  Future<List<TeamMember>> listTeam() async {
    final r = await _send((h) => _c.get(_u('/v1/users'), headers: h));
    return [
      for (final e in (_json(r)['items'] as List).cast<Map>())
        TeamMember.fromApi(e.cast<String, dynamic>())
    ];
  }

  @override
  Future<TeamMember> createMember({
    required String name,
    required String email,
    required String role,
    required String password,
    String? pin,
  }) async {
    final r = await _send((h) => _c.post(_u('/v1/users'),
        headers: h,
        body: jsonEncode({
          'name': name.trim(),
          'email': email.trim(),
          'role': role,
          'password': password,
          if (pin != null && pin.isNotEmpty) 'pin': pin,
        })));
    return TeamMember.fromApi(_json(r));
  }

  @override
  Future<TeamMember> updateMember(
    String id, {
    String? name,
    String? role,
    bool? active,
    String? password,
    String? pin,
  }) async {
    final r = await _send((h) => _c.patch(_u('/v1/users/$id'),
        headers: h,
        body: jsonEncode({
          if (name != null) 'name': name.trim(),
          if (role != null) 'role': role,
          if (active != null) 'active': active,
          if (password != null) 'password': password,
          if (pin != null) 'pin': pin,
        })));
    return TeamMember.fromApi(_json(r));
  }

  @override
  Future<AuthTokens> changePassword(String current, String next) async {
    final r = await _send((h) => _c.post(_u('/v1/me/password'),
        headers: h, body: jsonEncode({'current_password': current, 'new_password': next})));
    final j = _json(r);
    return AuthTokens(j['access_token'] as String, (j['refresh_token'] as String?) ?? '');
  }

  // ---------- retur ----------

  @override
  Future<RemoteReturn> submitReturn({
    required String refundId,
    required String orderUuid,
    required bool fullVoid,
    required Map<String, int> items,
    required String reason,
    required String pin,
  }) async {
    final r = await _send((h) => _c.post(_u('/v1/transactions/$orderUuid/returns'),
        headers: h,
        body: jsonEncode({
          'id': refundId,
          'kind': fullVoid ? 'void' : 'partial',
          if (!fullVoid)
            'items': [
              for (final e in items.entries) {'product_id': e.key, 'qty': e.value}
            ],
          'reason': reason,
          'manager_pin': pin,
        })));
    final j = _json(r);
    return RemoteReturn(
        amount: (j['amount'] as num).toInt(), approvedBy: (j['approved_by'] as String?) ?? '');
  }

  // ---------- pembayaran ----------

  @override
  Future<QrisCharge> createQris({required String orderUuid, required int amount}) =>
      throw const SyncException('QRIS belum didukung server', permanent: true);

  @override
  Future<QrisState> status(String chargeId) =>
      throw const SyncException('QRIS belum didukung server', permanent: true);
}
