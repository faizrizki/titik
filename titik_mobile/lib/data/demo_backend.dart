import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../core/format.dart';
import '../core/pricing.dart';
import 'backend.dart';
import 'demo_seed.dart';
import 'models.dart';

/// Server simulasi di dalam aplikasi (mode demo / tes). Meniru kontrak API:
/// idempotensi per UUID, delta pull dengan kursor dan tombstone, tanda stok
/// negatif, verifikasi total (BR-11), dan webhook QRIS bertanda tangan (BR-10).
///
/// Dipakai bila `API_BASE_URL` tidak diisi. Bukan pengganti backend sungguhan.
class DemoBackend
    implements SyncApi, AuthApi, PaymentGateway, CatalogAdminApi, TeamApi, AccountApi {
  DemoBackend({DateTime Function()? now, this.autoPayAfter = const Duration(seconds: 8)})
      : _now = now ?? DateTime.now {
    _seed();
  }

  final DateTime Function() _now;

  /// QRIS demo otomatis lunas setelah jeda ini (null = hanya lewat webhook).
  final Duration? autoPayAfter;
  static const webhookSecret = 'demo-webhook-secret';

  // ---- kendali simulasi (tes) ----
  bool online = true;
  int _failNext = 0;
  bool _failPermanent = false;
  void failNext(int n, {bool permanent = false}) {
    _failNext = n;
    _failPermanent = permanent;
  }

  int pushCalls = 0;

  // ---- data server ----
  int _version = 0;
  final Map<String, (int, ProductCategory)> _cats = {};
  final Map<String, (int, Product)> _prods = {};
  final Map<String, int> _tombstoneVersion = {};
  final Map<String, int> serverStock = {};
  final Map<String, int> _stockVersion = {};
  final List<StockMove> _moves = [];
  String _actor = 'Anda';
  String _actorId = '';
  final Map<String, (int, int)> _priceVersion = {}; // productId -> (versi, harga)
  final Map<String, Map<String, dynamic>> orders = {};
  final Map<String, Set<String>> orderFlags = {};
  final Map<String, Map<String, dynamic>> refunds = {};
  final Map<String, Map<String, dynamic>> shifts = {};
  final Map<String, Map<String, dynamic>> _charges = {};
  final Set<String> _webhookEvents = {};
  int taxBps = 0;
  int _loginFails = 0;

  void _seed() {
    for (final c in const [('c1', 'Kopi'), ('c2', 'Non-kopi'), ('c3', 'Makanan')]) {
      _cats[c.$1] = (++_version, ProductCategory(id: c.$1, name: c.$2));
    }
    void prod(String id, String sku, String name, String cat, int price, int stock,
        {int min = 5}) {
      _prods[id] = (
        ++_version,
        Product(
            id: id,
            sku: sku,
            name: name,
            category: '',
            categoryId: cat,
            price: price,
            barcode: '89900000000${id.substring(1).padLeft(2, '0')}',
            minStock: min)
      );
      serverStock[id] = stock;
      _stockVersion[id] = ++_version;
    }

    prod('p1', 'KOP-001', 'Kopi susu gula aren', 'c1', 18000, 42);
    prod('p2', 'KOP-002', 'Americano', 'c1', 15000, 38);
    prod('p3', 'KOP-003', 'Cappuccino', 'c1', 22000, 5);
    prod('p4', 'NON-001', 'Matcha latte', 'c2', 24000, 3);
    prod('p5', 'NON-002', 'Es teh lemon', 'c2', 12000, 25);
    prod('p6', 'MKN-001', 'Croissant butter', 'c3', 20000, 12);
    prod('p7', 'MKN-002', 'Roti bakar cokelat', 'c3', 16000, 9);
  }

  /// Katalog awal server simulasi (dipakai untuk membuat riwayat contoh).
  List<Product> get catalog => [for (final e in _prods.values) e.$2];

  /// Mendaftarkan riwayat contoh ke server simulasi, supaya retur atas transaksi
  /// contoh tidak ditolak ("pesanan asal tidak ditemukan").
  void registerHistory(DemoHistory h) => registerSynced(h.txns, h.shifts, h.refunds);

  /// Juga dipakai setelah halaman dimuat ulang: server simulasi mulai kosong,
  /// sedangkan data lokal yang sudah tersinkron masih ada di peramban.
  void registerSynced(Iterable<Txn> txns, Iterable<Shift> shiftList, Iterable<Refund> refundList) {
    for (final t in txns) {
      if (t.synced) orders[t.uuid] = t.toApiJson();
    }
    for (final s in shiftList) {
      if (!s.isOpen) shifts[s.uuid] = s.toJson();
    }
    for (final r in refundList) {
      refunds[r.uuid] = r.toJson();
    }
  }

  /// Setelah halaman dimuat ulang server simulasi kembali ke katalog awal, padahal admin
  /// mungkin sudah mengubah katalog di peramban ini. Samakan server dengan data lokal.
  void registerCatalog(Iterable<Product> local) {
    if (local.isEmpty) return;
    final keep = {for (final p in local) p.id};
    for (final id in _prods.keys.toList()) {
      if (!keep.contains(id)) deleteProduct(id);
    }
    for (final p in local) {
      _prods[p.id] = (++_version, p);
      if (_priceVersion[p.id]?.$2 != p.price) _priceVersion[p.id] = (_version, p.price);
      serverStock.putIfAbsent(p.id, () => 0);
    }
  }

  // ===== CatalogAdminApi =====
  @override
  Future<Product> createProduct({
    required String sku,
    required String name,
    required String categoryId,
    required String categoryName,
    required int price,
    int initialStock = 0,
  }) async {
    _gate();
    final code = sku.trim();
    if (code.isEmpty || name.trim().isEmpty || price < 0 || initialStock < 0) {
      throw const SyncException('SKU dan nama wajib; harga dan stok tidak boleh negatif.',
          permanent: true, status: 422);
    }
    if (_prods.values.any((e) => e.$2.sku.toLowerCase() == code.toLowerCase())) {
      throw SyncException('SKU "$code" sudah dipakai produk lain.', permanent: true, status: 409);
    }
    final id = 'p-${_now().microsecondsSinceEpoch.toRadixString(36)}';
    final p = Product(
        id: id,
        sku: code,
        name: name.trim(),
        category: categoryName,
        categoryId: categoryId,
        price: price);
    _prods[id] = (++_version, p);
    serverStock[id] = initialStock;
    _stockVersion[id] = ++_version;
    if (initialStock > 0) _move(id, initialStock, 'opening');
    return p;
  }

  @override
  Future<Product> updateProduct(
    String id, {
    required String name,
    required String categoryId,
    required String categoryName,
    required int price,
  }) async {
    _gate();
    final cur = _prods[id];
    if (cur == null) {
      throw const SyncException('Produk tidak ditemukan.', permanent: true, status: 404);
    }
    if (name.trim().isEmpty || price < 0) {
      throw const SyncException('Nama wajib dan harga tidak boleh negatif.',
          permanent: true, status: 422);
    }
    final p = cur.$2.copyWith(
        name: name.trim(), category: categoryName, categoryId: categoryId, price: price);
    _prods[id] = (++_version, p);
    if (cur.$2.price != price) _priceVersion[id] = (_version, price);
    return p;
  }

  @override
  Future<void> deactivateProduct(String id) async {
    _gate();
    if (!_prods.containsKey(id)) {
      throw const SyncException('Produk tidak ditemukan.', permanent: true, status: 404);
    }
    deleteProduct(id);
  }

  void _move(String pid, int delta, String reason, {String ref = '', String note = '', String by = ''}) {
    _moves.add(StockMove(
        id: '${_moves.length + 1}',
        productId: pid,
        delta: delta,
        reason: reason,
        time: _now(),
        note: note,
        by: by));
  }

  @override
  Future<int> adjustStock(String productId, int delta, String note) async {
    _gate();
    if (!_prods.containsKey(productId)) {
      throw const SyncException('Produk tidak ditemukan.', permanent: true, status: 404);
    }
    if (delta == 0 || note.trim().isEmpty) {
      throw const SyncException('Jumlah tidak boleh nol dan alasan wajib diisi.',
          permanent: true, status: 422);
    }
    final cur = serverStock[productId] ?? 0;
    if (cur + delta < 0) {
      throw SyncException('Stok tidak boleh negatif (sekarang $cur).',
          permanent: true, status: 422);
    }
    serverStock[productId] = cur + delta;
    _stockVersion[productId] = ++_version;
    _move(productId, delta, 'adjustment', note: note.trim(), by: _actor);
    return cur + delta;
  }

  /// Audit log simulasi: diturunkan dari retur yang sudah diterima dan penyesuaian stok.
  @override
  Future<List<AuditRow>> auditLog({int limit = 100}) async {
    _gate();
    final rows = <AuditRow>[
      for (final r in refunds.values)
        AuditRow(
          id: 'r-${r['uuid']}',
          actor: (r['approvedByName'] as String?) ?? '',
          action: 'return.approve',
          entityId: r['orderUuid'] as String,
          time: DateTime.fromMillisecondsSinceEpoch((r['time'] as num).toInt()),
          void_: r['fullVoid'] == true,
          detail: '${rupiah((r['amount'] as num).toInt())} · ${r['reason'] ?? ''}',
        ),
      for (final m in _moves)
        if (m.reason == 'adjustment')
          AuditRow(
            id: 's-${m.id}',
            actor: m.by,
            action: 'stock.adjust',
            entityId: m.productId,
            time: m.time,
            detail: '${m.delta > 0 ? '+${m.delta}' : '${m.delta}'} · ${m.note}',
          ),
      ..._teamAudit,
    ]..sort((a, b) => b.time.compareTo(a.time));
    return rows.take(limit).toList();
  }

  @override
  Future<List<StockMove>> stockMovements({String? productId, int limit = 100}) async {
    _gate();
    return [
      for (final m in _moves.reversed)
        if (productId == null || productId.isEmpty || m.productId == productId) m
    ].take(limit).toList();
  }

  // ---- ubah katalog di sisi server (dipakai tes) ----
  void setPrice(String id, int price) {
    final (_, p) = _prods[id]!;
    _prods[id] = (++_version, p.copyWith(price: price));
    _priceVersion[id] = (_version, price);
  }

  void deleteProduct(String id) {
    _prods.remove(id);
    _tombstoneVersion[id] = ++_version;
  }

  void setServerStock(String id, int balance) {
    serverStock[id] = balance;
    _stockVersion[id] = ++_version;
  }

  void _gate() {
    if (!online) throw const SyncException('Tidak ada koneksi', permanent: false);
    if (_failNext > 0) {
      _failNext--;
      throw SyncException(_failPermanent ? 'Data tidak valid' : 'Server error',
          permanent: _failPermanent, status: _failPermanent ? 422 : 503);
    }
  }

  // ===== AuthApi =====
  // Akun yang sama dengan seed titik_api (kata sandi rahasia123).
  // Tim demo hidup di memori perangkat ini (hilang saat aplikasi dimuat ulang).
  final Map<String, _DemoAcct> _accts = {
    for (final a in [
      _DemoAcct('u-sari', 'Sari Lestari', 'sari@kopisudut.id', 'cashier'),
      _DemoAcct('u-dimas', 'Dimas Prakoso', 'dimas@kopisudut.id', 'manager', pin: '1234'),
      _DemoAcct('u-owner', 'Owner Kopi Sudut', 'owner@kopisudut.id', 'owner', pin: '1234'),
    ])
      a.email: a
  };
  final List<AuditRow> _teamAudit = [];
  int _acctSeq = 0;

  @override
  Future<(Session, AuthTokens)> login(String email, String password) async {
    if (!online) throw const SyncException('Tidak ada koneksi');
    if (_loginFails >= 5) {
      throw const SyncException('Terlalu banyak percobaan. Coba lagi nanti.',
          permanent: false, status: 429);
    }
    final user = _accts[email.trim().toLowerCase()];
    if (user == null || !user.active || password != user.password) {
      _loginFails++;
      throw const SyncException('Email atau kata sandi salah.', permanent: true, status: 401);
    }
    _loginFails = 0;
    _actor = user.name;
    _actorId = user.id;
    const salt = 'demo-salt';
    return (
      Session(
        userId: user.id,
        name: user.name,
        role: user.role,
        tenantId: 't-kopi-sudut',
        businessName: 'Kopi Sudut',
        branchId: 'b-dipatiukur',
        branchName: 'Sudut Dipatiukur',
        taxBps: taxBps,
        // Manajer dan owner dapat menyetujui void/retur dengan PIN 1234 (sama dengan titik_api).
        approvers: [
          for (final u in _accts.values)
            if (u.role != 'cashier' && u.active && u.pin != null)
              Approver(id: u.id, name: u.name, salt: salt, pinHash: hashPin(salt, u.pin!)),
        ],
        mustChangePassword: user.mustChange,
      ),
      const AuthTokens('demo-access', 'demo-refresh')
    );
  }

  // ===== TeamApi / AccountApi =====

  static SyncException _bad(String m, [int status = 422]) =>
      SyncException(m, permanent: true, status: status);

  TeamMember _view(_DemoAcct a) => TeamMember(
      id: a.id,
      name: a.name,
      email: a.email,
      role: a.role,
      active: a.active,
      hasPin: a.pin != null,
      mustChangePassword: a.mustChange);

  void _audit(String action, _DemoAcct target, [Map<String, String> extra = const {}]) {
    final meta = {'name': target.name, ...extra};
    _teamAudit.add(AuditRow.fromApi({
      'id': 'u-${_teamAudit.length + 1}',
      'actor': _actor,
      'action': action,
      'entity_id': target.id,
      'created_at': _now().toUtc().toIso8601String(),
      'meta': meta,
    }));
  }

  void _needOwner() {
    final me = _accts.values.where((a) => a.id == _actorId).firstOrNull;
    if (me == null || me.role != 'owner') {
      throw _bad('hanya owner yang boleh mengelola tim', 403);
    }
  }

  @override
  Future<List<TeamMember>> listTeam() async {
    _gate();
    final list = _accts.values.map(_view).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  @override
  Future<TeamMember> createMember({
    required String name,
    required String email,
    required String role,
    required String password,
    String? pin,
  }) async {
    _gate();
    _needOwner();
    final n = name.trim(), e = email.trim();
    if (n.isEmpty || n.length > 80) throw _bad('nama wajib diisi (maks. 80 karakter)');
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(e)) throw _bad('email tidak valid');
    if (!const {'owner', 'manager', 'cashier'}.contains(role)) {
      throw _bad('peran harus owner, manager, atau cashier');
    }
    if (password.length < 8) throw _bad('kata sandi sementara minimal 8 karakter');
    if (pin != null && pin.isNotEmpty && !RegExp(r'^[0-9]{4,6}$').hasMatch(pin)) {
      throw _bad('PIN harus 4-6 angka');
    }
    if (_accts.containsKey(e.toLowerCase())) throw _bad('data sudah ada', 409);
    final a = _DemoAcct('u-new-${++_acctSeq}', n, e, role,
        password: password, pin: (pin == null || pin.isEmpty) ? null : pin, mustChange: true);
    _accts[e.toLowerCase()] = a;
    _audit('user.create', a, {'email': e, 'role': role});
    return _view(a);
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
    _gate();
    _needOwner();
    final a = _accts.values.where((x) => x.id == id).firstOrNull;
    if (a == null) throw _bad('data tidak ditemukan', 404);
    if (name == null && role == null && active == null && password == null && pin == null) {
      throw _bad('tidak ada perubahan');
    }
    if (name != null && (name.trim().isEmpty || name.trim().length > 80)) {
      throw _bad('nama wajib diisi (maks. 80 karakter)');
    }
    if (role != null && !const {'owner', 'manager', 'cashier'}.contains(role)) {
      throw _bad('peran harus owner, manager, atau cashier');
    }
    if (password != null && password.length < 8) {
      throw _bad('kata sandi sementara minimal 8 karakter');
    }
    if (pin != null && !RegExp(r'^[0-9]{4,6}$').hasMatch(pin)) throw _bad('PIN harus 4-6 angka');
    final self = a.id == _actorId;
    final otherOwners = _accts.values
        .where((x) => x.id != a.id && x.role == 'owner' && x.active)
        .length;
    final events = <(String, Map<String, String>)>[];
    if (role != null && role != a.role) {
      if (self) throw _bad('tidak boleh mengubah peran akun sendiri');
      if (a.role == 'owner' && a.active && otherOwners < 1) {
        throw _bad('tenant harus punya minimal satu owner aktif');
      }
      events.add(('user.role', {'from': a.role, 'to': role}));
    }
    if (active != null && active != a.active) {
      if (!active) {
        if (self) throw _bad('tidak boleh menonaktifkan akun sendiri');
        if (a.role == 'owner' && otherOwners < 1) {
          throw _bad('tenant harus punya minimal satu owner aktif');
        }
      }
      events.add((active ? 'user.activate' : 'user.deactivate', {}));
    }
    if (password != null) events.add(('user.reset_password', {}));
    if (pin != null) events.add(('user.set_pin', {}));
    // semua validasi lolos: terapkan
    if (name != null) a.name = name.trim();
    if (role != null) a.role = role;
    if (active != null) a.active = active;
    if (password != null) {
      a.password = password;
      a.mustChange = true;
    }
    if (pin != null) a.pin = pin;
    for (final e in events) {
      _audit(e.$1, a, {'email': a.email, ...e.$2});
    }
    return _view(a);
  }

  @override
  Future<AuthTokens> changePassword(String current, String next) async {
    _gate();
    final me = _accts.values.where((a) => a.id == _actorId).firstOrNull;
    if (me == null) throw const SyncException('Sesi berakhir', status: 401, authExpired: true);
    if (current != me.password) throw _bad('kata sandi saat ini salah', 403);
    if (next.length < 8) throw _bad('kata sandi baru minimal 8 karakter');
    if (next == current) throw _bad('kata sandi baru harus berbeda');
    me.password = next;
    me.mustChange = false;
    return const AuthTokens('demo-access', 'demo-refresh');
  }

  @override
  Future<AuthTokens> refresh(String refreshToken) async {
    if (!online) throw const SyncException('Tidak ada koneksi');
    if (refreshToken != 'demo-refresh') {
      throw const SyncException('Sesi berakhir', permanent: true, status: 401, authExpired: true);
    }
    return const AuthTokens('demo-access', 'demo-refresh');
  }

  @override
  Future<void> logout(String refreshToken) async {}

  // ===== SyncApi =====
  @override
  Future<PushResult> push(OutboxItem item) async {
    pushCalls++;
    _gate();
    switch (item.type) {
      case 'shift':
        shifts[item.id] = item.payload;
        return const PushResult();
      case 'order':
        return _pushOrder(item);
      case 'refund':
        return _pushRefund(item);
      default:
        throw SyncException('Jenis tidak dikenal: ${item.type}', permanent: true, status: 400);
    }
  }

  PushResult _pushOrder(OutboxItem item) {
    final o = item.payload;
    final uuid = o['uuid'] as String;
    if (orders.containsKey(uuid)) return const PushResult(duplicate: true); // BR-05
    final items = (o['items'] as List?) ?? const [];
    if (items.isEmpty) {
      throw const SyncException('Pesanan tanpa item', permanent: true, status: 422);
    }
    // Hitung ulang dengan aturan yang sama (BR-11); harga & nama dari snapshot klien.
    final lines = [
      for (final i in items.cast<Map>())
        PriceLine((i['unitPrice'] as num).toInt(), (i['qty'] as num).toInt(),
            Discount.fromJson((i['discount'] as Map?)?.cast<String, dynamic>()))
    ];
    final t = computeTotals(lines,
        txnDiscount: Discount.fromJson((o['txnDiscount'] as Map?)?.cast<String, dynamic>()),
        taxBps: (o['taxBps'] as num?)?.toInt() ?? 0);
    if (t.total != (o['total'] as num).toInt()) {
      throw const SyncException('Total tidak cocok dengan perhitungan server',
          permanent: true, status: 422);
    }
    final flags = <String>{};
    for (final i in items.cast<Map>()) {
      final pid = i['productId'] as String;
      final bal = (serverStock[pid] ?? 0) - (i['qty'] as num).toInt();
      serverStock[pid] = bal;
      _stockVersion[pid] = ++_version;
      _move(pid, -(i['qty'] as num).toInt(), 'sale', ref: uuid);
      if (bal < 0) flags.add('negative_stock'); // BR-06: tetap diterima
    }
    orders[uuid] = o;
    if (flags.isNotEmpty) orderFlags[uuid] = flags;
    return PushResult(flags: flags.toList());
  }

  PushResult _pushRefund(OutboxItem item) {
    final r = item.payload;
    final uuid = r['uuid'] as String;
    if (refunds.containsKey(uuid)) return const PushResult(duplicate: true);
    if (!orders.containsKey(r['orderUuid'])) {
      throw const SyncException('Pesanan asal tidak ditemukan', permanent: true, status: 404);
    }
    if ((r['reason'] as String? ?? '').trim().isEmpty || (r['approvedById'] as String? ?? '').isEmpty) {
      throw const SyncException('Alasan dan persetujuan manajer wajib (BR-07)',
          permanent: true, status: 422);
    }
    for (final e in (r['items'] as Map).entries) {
      serverStock[e.key as String] = (serverStock[e.key] ?? 0) + (e.value as num).toInt();
      _stockVersion[e.key as String] = ++_version;
      _move(e.key as String, (e.value as num).toInt(), r['fullVoid'] == true ? 'void' : 'return',
          ref: uuid);
    }
    refunds[uuid] = r;
    return const PushResult();
  }

  @override
  Future<ChangePage> changes(String kind, String? cursor, {int limit = 200}) async {
    _gate();
    // Demo hanya punya satu perangkat: semua transaksi sudah ada di sisi lokal.
    if (kind == SyncKind.txn) return const ChangePage();
    final since = int.tryParse(cursor ?? '') ?? 0;
    final rows = <(int, Map<String, dynamic>)>[];
    final dead = <(int, String)>[];
    switch (kind) {
      case SyncKind.category:
        for (final e in _cats.values) {
          if (e.$1 > since) rows.add((e.$1, e.$2.toJson()));
        }
      case SyncKind.product:
        for (final e in _prods.values) {
          if (e.$1 > since) rows.add((e.$1, e.$2.toJson()));
        }
        for (final e in _tombstoneVersion.entries) {
          if (e.value > since) dead.add((e.value, e.key));
        }
      case SyncKind.price:
        for (final e in _priceVersion.entries) {
          if (e.value.$1 > since) rows.add((e.value.$1, {'productId': e.key, 'price': e.value.$2}));
        }
      case SyncKind.stock:
        for (final e in _stockVersion.entries) {
          if (e.value > since) {
            rows.add((e.value, {'productId': e.key, 'balance': serverStock[e.key] ?? 0}));
          }
        }
      default:
        throw SyncException('Jenis tidak dikenal: $kind', permanent: true, status: 400);
    }
    final all = <(int, Object)>[...rows, ...dead]..sort((a, b) => a.$1.compareTo(b.$1));
    final page = all.take(limit).toList();
    final more = all.length > page.length;
    final items = <Map<String, dynamic>>[];
    final ids = <String>[];
    for (final e in page) {
      if (e.$2 is String) {
        ids.add(e.$2 as String);
      } else {
        items.add(e.$2 as Map<String, dynamic>);
      }
    }
    final next = page.isEmpty ? cursor : '${page.last.$1}';
    return ChangePage(items: items, deletedIds: ids, nextCursor: next, hasMore: more);
  }

  // ===== PaymentGateway =====
  @override
  Future<QrisCharge> createQris({required String orderUuid, required int amount}) async {
    if (!online) throw const SyncException('Tidak ada koneksi');
    final id = 'qr-${_charges.length + 1}-${Random().nextInt(1 << 20)}';
    final exp = _now().add(const Duration(minutes: 15));
    _charges[id] = {
      'orderUuid': orderUuid,
      'amount': amount,
      'expiresAt': exp,
      'paidAt': autoPayAfter == null ? null : _now().add(autoPayAfter!),
      'paid': false,
    };
    return QrisCharge(id: id, qrString: 'DEMO-QRIS|$id|$amount|$orderUuid', amount: amount, expiresAt: exp);
  }

  @override
  Future<QrisState> status(String chargeId) async {
    if (!online) throw const SyncException('Tidak ada koneksi');
    final c = _charges[chargeId];
    if (c == null) throw const SyncException('Tagihan tidak ditemukan', permanent: true, status: 404);
    final paidAt = c['paidAt'] as DateTime?;
    if (paidAt != null && !_now().isBefore(paidAt)) {
      // Dalam demo, "webhook" datang dari simulasi pembayaran.
      c['paid'] = true;
    }
    if (c['paid'] == true) return QrisState.paid;
    if (_now().isAfter(c['expiresAt'] as DateTime)) return QrisState.expired;
    return QrisState.pending;
  }

  /// Tanda tangan webhook yang sah untuk [body].
  static String sign(String body) =>
      Hmac(sha256, utf8.encode(webhookSecret)).convert(utf8.encode(body)).toString();

  /// Webhook gateway (BR-10): tanda tangan wajib valid, diproses sekali.
  /// Mengembalikan true bila diproses, false bila duplikat.
  bool handleWebhook(String body, String signature) {
    if (sign(body) != signature) {
      throw const SyncException('Tanda tangan webhook tidak valid', permanent: true, status: 401);
    }
    final j = jsonDecode(body) as Map<String, dynamic>;
    final eventId = j['eventId'] as String;
    if (!_webhookEvents.add(eventId)) return false;
    final c = _charges[j['chargeId']];
    if (c == null) {
      throw const SyncException('Tagihan tidak ditemukan', permanent: true, status: 404);
    }
    if (j['status'] == 'paid') c['paid'] = true;
    return true;
  }
}

class _DemoAcct {
  _DemoAcct(this.id, this.name, this.email, this.role,
      {this.password = 'rahasia123', this.pin, this.mustChange = false});
  final String id;
  String name;
  final String email;
  String role;
  bool active = true;
  String password;
  String? pin;
  bool mustChange;
}

