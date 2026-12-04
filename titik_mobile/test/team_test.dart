import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:titik_mobile/app.dart';
import 'package:titik_mobile/core/format.dart';
import 'package:titik_mobile/data/app_state.dart';
import 'package:titik_mobile/data/backend.dart';
import 'package:titik_mobile/data/demo_backend.dart';
import 'package:titik_mobile/data/models.dart';
import 'package:titik_mobile/data/titik_api_backend.dart';
import 'package:titik_mobile/features/admin_screens.dart';
import 'package:titik_mobile/features/admin_team.dart';
import 'package:titik_mobile/features/password_screen.dart';

import 'helpers.dart';

/// Perangkat yang masuk sebagai [email] dengan tim dan akun terhubung ke server simulasi.
Future<Rig> _rigAs(String email, {DemoBackend? server, String password = 'rahasia123'}) async {
  final r = await Rig.create(online: true, server: server);
  await r.state.logout();
  await r.state.login(email, password);
  r.state
    ..catalogAdmin = r.server
    ..team = r.server
    ..account = r.server;
  AppState.I = r.state;
  return r;
}

void _size(WidgetTester t) {
  t.view.physicalSize = const Size(900 * 2, 900 * 2);
  t.view.devicePixelRatio = 2;
  t.platformDispatcher.textScaleFactorTestValue = .55;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}

/// Masuk sebagai [email] hanya untuk melihat sesinya. DemoBackend bersama mengingat
/// pelaku terakhir yang masuk, jadi pelaku semula dipulihkan sesudahnya.
Future<Session> _peek(Rig owner, String email, String pw) async {
  final (s, _) = await owner.server.login(email, pw);
  await owner.server.login('owner@kopisudut.id', 'rahasia123');
  return s;
}

Future<SyncException> _syncErr(Future<void> Function() f) async {
  try {
    await f();
  } on SyncException catch (e) {
    return e;
  }
  fail('seharusnya melempar SyncException');
}

void main() {
  group('tim di server simulasi (demo)', () {
    test('owner menambah anggota; anggota baru masuk dengan kata sandi sementara dan wajib menggantinya', () async {
      final o = await _rigAs('owner@kopisudut.id');
      final m = await o.state.createMember(
          name: 'Budi', email: 'Budi@kopisudut.id', role: 'cashier', password: 'sementara1');
      expect(m.mustChangePassword, isTrue);
      expect(m.active, isTrue);
      expect((await o.state.listTeam()).map((e) => e.name), contains('Budi'));

      final b = await _rigAs('budi@kopisudut.id', server: o.server, password: 'sementara1');
      expect(b.state.session!.role, 'cashier');
      expect(b.state.mustChangePassword, isTrue);

      await b.state.changePassword('sementara1', 'baruBARU99');
      expect(b.state.mustChangePassword, isFalse);
      // tanda tersimpan di database lokal: setelah aplikasi dibuka ulang tetap bersih
      await b.restart();
      expect(b.state.session!.mustChangePassword, isFalse);

      expect(await _syncErr(() => b.server.login('budi@kopisudut.id', 'sementara1').then((_) {})), isA<SyncException>());
      final (s, _) = await b.server.login('budi@kopisudut.id', 'baruBARU99');
      expect(s.mustChangePassword, isFalse);
    });

    test('tanda wajib ganti tetap ada setelah aplikasi dibuka ulang sebelum diganti', () async {
      final o = await _rigAs('owner@kopisudut.id');
      await o.state.createMember(
          name: 'Budi', email: 'budi@kopisudut.id', role: 'cashier', password: 'sementara1');
      final b = await _rigAs('budi@kopisudut.id', server: o.server, password: 'sementara1');
      await b.restart();
      expect(b.state.mustChangePassword, isTrue);
    });

    test('ganti kata sandi: validasi', () async {
      final o = await _rigAs('owner@kopisudut.id');
      for (final (cur, next, msg) in [
        ('salah', 'barubaru12', 'saat ini salah'),
        ('rahasia123', 'pendek', 'minimal 8'),
        ('rahasia123', 'rahasia123', 'berbeda'),
      ]) {
        final e = await _syncErr(() => o.state.changePassword(cur, next));
        expect(e.message, contains(msg));
      }
      expect(o.state.mustChangePassword, isFalse);
    });

    test('hanya owner yang mengelola; manajer boleh melihat; kasir tidak', () async {
      final o = await _rigAs('owner@kopisudut.id');
      final mgr = await _rigAs('dimas@kopisudut.id', server: o.server);
      final cashier = await _rigAs('sari@kopisudut.id', server: o.server);

      expect((await mgr.state.listTeam()), hasLength(3));
      expect(
          () => mgr.state.createMember(
              name: 'X', email: 'x@y.id', role: 'cashier', password: 'sementara1'),
          throwsA(isA<BusinessRuleException>()));
      expect(() => mgr.state.updateMember('u-sari', active: false),
          throwsA(isA<BusinessRuleException>()));
      expect(() => cashier.state.listTeam(), throwsA(isA<BusinessRuleException>()));

      // server menolak juga bila klien dilewati
      final e = await _syncErr(
          () => mgr.server.createMember(name: 'X', email: 'x@y.id', role: 'cashier', password: 'sementara1').then((_) {}));
      expect(e.status, 403);
    });

    test('validasi buat akun dan email kembar', () async {
      final o = await _rigAs('owner@kopisudut.id');
      Future<SyncException> create(String name, String email, String role, String pw, [String? pin]) =>
          _syncErr(() => o.state
              .createMember(name: name, email: email, role: role, password: pw, pin: pin)
              .then((_) {}));
      expect((await create('', 'a@b.id', 'cashier', 'sementara1')).message, contains('nama'));
      expect((await create('A', 'bukan-email', 'cashier', 'sementara1')).message, contains('email'));
      expect((await create('A', 'a@b.id', 'dewa', 'sementara1')).message, contains('peran'));
      expect((await create('A', 'a@b.id', 'cashier', 'pendek')).message, contains('minimal 8'));
      expect((await create('A', 'a@b.id', 'manager', 'sementara1', '12')).message, contains('PIN'));
      final dup = await create('Sari 2', 'SARI@kopisudut.id', 'cashier', 'sementara1');
      expect(dup.status, 409);
    });

    test('menonaktifkan memutus akses; mengaktifkan memulihkan', () async {
      final o = await _rigAs('owner@kopisudut.id');
      await o.state.updateMember('u-sari', active: false);
      expect((await o.state.listTeam()).firstWhere((m) => m.id == 'u-sari').active, isFalse);
      final e = await _syncErr(() => o.server.login('sari@kopisudut.id', 'rahasia123').then((_) {}));
      expect(e.status, 401);
      await o.state.updateMember('u-sari', active: true);
      final (s, _) = await o.server.login('sari@kopisudut.id', 'rahasia123');
      expect(s.role, 'cashier');
    });

    test('perubahan peran berlaku saat masuk berikutnya', () async {
      final o = await _rigAs('owner@kopisudut.id');
      await o.state.updateMember('u-sari', role: 'manager');
      final (s, _) = await o.server.login('sari@kopisudut.id', 'rahasia123');
      expect(s.role, 'manager');
      expect(await _syncErr(() => o.state.updateMember('u-sari', role: 'dewa').then((_) {})),
          isA<SyncException>());
    });

    test('pengaman: akun sendiri dan owner terakhir', () async {
      final o = await _rigAs('owner@kopisudut.id');
      for (final f in [
        () => o.state.updateMember('u-owner', active: false),
        () => o.state.updateMember('u-owner', role: 'manager'),
      ]) {
        expect((await _syncErr(() => f().then((_) {}))).status, 422);
      }
      // owner kedua boleh ada; lalu owner pertama dinonaktifkan oleh owner kedua
      await o.state.createMember(
          name: 'Dua', email: 'dua@kopisudut.id', role: 'owner', password: 'sementara1');
      final two = await _rigAs('dua@kopisudut.id', server: o.server, password: 'sementara1');
      await two.state.updateMember('u-owner', active: false);
      // satu-satunya owner aktif tidak bisa dinonaktifkan oleh dirinya sendiri
      expect((await _syncErr(() => two.state.updateMember(two.state.session!.userId, active: false).then((_) {}))).status, 422);
      expect((await two.state.listTeam()).where((m) => m.role == 'owner' && m.active), hasLength(1));
    });

    test('PIN manajer baru dipakai untuk menyetujui; PIN bisa diganti; reset kata sandi mewajibkan ganti', () async {
      final o = await _rigAs('owner@kopisudut.id');
      final m = await o.state.createMember(
          name: 'Budi', email: 'budi@kopisudut.id', role: 'manager', password: 'sementara1', pin: '4321');
      expect(m.hasPin, isTrue);
      final budi = (await _peek(o, 'budi@kopisudut.id', 'sementara1'))
          .approvers
          .firstWhere((a) => a.id == m.id);
      expect(hashPin(budi.salt, '4321'), budi.pinHash);

      await o.state.updateMember(m.id, pin: '9999');
      final budi2 = (await _peek(o, 'budi@kopisudut.id', 'sementara1'))
          .approvers
          .firstWhere((a) => a.id == m.id);
      expect(hashPin(budi2.salt, '9999'), budi2.pinHash);

      await o.state.updateMember(m.id, password: 'resetbaru1');
      expect((await _syncErr(() => o.server.login('budi@kopisudut.id', 'sementara1').then((_) {}))).status, 401);
      expect((await _peek(o, 'budi@kopisudut.id', 'resetbaru1')).mustChangePassword, isTrue);

      // akun nonaktif tidak lagi bisa menyetujui
      await o.state.updateMember(m.id, active: false);
      expect((await _peek(o, 'dimas@kopisudut.id', 'rahasia123')).approvers.any((a) => a.id == m.id), isFalse);
    });

    test('perubahan tim tercatat di audit log', () async {
      final o = await _rigAs('owner@kopisudut.id');
      o.clock.advance(const Duration(minutes: 1));
      final m = await o.state.createMember(
          name: 'Budi', email: 'budi@kopisudut.id', role: 'cashier', password: 'sementara1');
      o.clock.advance(const Duration(minutes: 1));
      await o.state.updateMember(m.id, role: 'manager');
      o.clock.advance(const Duration(minutes: 1));
      await o.state.updateMember(m.id, active: false);
      final rows = (await o.state.auditLog()).where((r) => r.isTeam).toList();
      expect(rows.map((r) => r.title).toList(),
          ['Akun dinonaktifkan', 'Peran diubah', 'Anggota ditambahkan']);
      expect(rows[1].detail, 'Budi · Kasir → Manajer');
      expect(rows[2].detail, 'Budi · Kasir');
      expect(rows.every((r) => r.actor == 'Owner Kopi Sudut'), isTrue);
      expect(rows.any((r) => r.detail.contains('sementara1')), isFalse);
    });
  });

  test('tempPassword: panjang, alfabet tanpa karakter mirip, dan acak', () {
    final p = tempPassword(Random(1));
    expect(p, hasLength(10));
    expect(RegExp(r'^[a-km-zA-HJ-NP-Z2-9]+$').hasMatch(p), isTrue);
    expect(tempPassword(), isNot(tempPassword()));
  });

  group('TitikApiBackend: tim dan akun', () {
    TitikApiBackend api(MockClient c) =>
        TitikApiBackend(baseUrl: 'http://x', tokens: MemoryTokenStore(), client: c);

    test('listTeam, createMember, updateMember memakai endpoint dan badan yang benar', () async {
      final seen = <String>[];
      final a = api(MockClient((r) async {
        seen.add('${r.method} ${r.url.path} ${r.body}');
        final m = {
          'id': 'u1', 'name': 'Budi', 'email': 'budi@x.id', 'role': 'cashier',
          'active': true, 'has_pin': false, 'must_change_password': true
        };
        return switch ((r.method, r.url.path)) {
          ('GET', '/v1/users') => http.Response(jsonEncode({'items': [m]}), 200),
          ('POST', '/v1/users') => http.Response(jsonEncode(m), 201),
          _ => http.Response(jsonEncode({...m, 'active': false}), 200),
        };
      }));
      await a.tokens.write(const AuthTokens('tok', 'ref'));
      final list = await a.listTeam();
      expect(list.single.mustChangePassword, isTrue);
      expect(list.single.hasPin, isFalse);

      await a.createMember(
          name: ' Budi ', email: ' budi@x.id ', role: 'cashier', password: 'sementara1');
      expect(jsonDecode(seen[1].split('/v1/users ').last), {
        'name': 'Budi', 'email': 'budi@x.id', 'role': 'cashier', 'password': 'sementara1'
      });

      final u = await a.updateMember('u1', active: false, pin: '4321');
      expect(u.active, isFalse);
      expect(seen[2], startsWith('PATCH /v1/users/u1 '));
      expect(jsonDecode(seen[2].split('/v1/users/u1 ').last), {'active': false, 'pin': '4321'});
    });

    test('pesan galat server (422/409/403) diteruskan apa adanya dan permanen', () async {
      for (final code in [403, 409, 422]) {
        final a = api(MockClient((_) async => http.Response(
            jsonEncode({'error': {'code': 'x', 'message': 'pesan-$code'}}), code)));
        await a.tokens.write(const AuthTokens('tok', 'ref'));
        final e = await _syncErr(() => a.updateMember('u1', active: false).then((_) {}));
        expect(e.message, 'pesan-$code');
        expect(e.permanent, isTrue);
        expect(e.status, code);
      }
    });

    test('changePassword mengirim sandi lama/baru dan mengembalikan token baru', () async {
      late http.Request seen;
      final a = api(MockClient((r) async {
        seen = r;
        return http.Response(
            jsonEncode({'access_token': 'A2', 'refresh_token': 'R2', 'user': {}}), 200);
      }));
      await a.tokens.write(const AuthTokens('tok', 'ref'));
      final t = await a.changePassword('lama', 'baruBARU99');
      expect(seen.url.path, '/v1/me/password');
      expect(jsonDecode(seen.body), {'current_password': 'lama', 'new_password': 'baruBARU99'});
      expect((t.access, t.refresh), ('A2', 'R2'));
    });

    test('login membaca must_change_password ke sesi', () async {
      final a = api(MockClient((r) async => r.url.path == '/v1/auth/login'
          ? http.Response(
              jsonEncode({
                'access_token': 'a', 'refresh_token': 'r',
                'user': {
                  'id': 'u1', 'name': 'Budi', 'email': 'b@x.id', 'role': 'cashier',
                  'tenant_id': 't', 'branch_id': 'b', 'must_change_password': true
                }
              }),
              200)
          : http.Response('{}', 404)));
      final (s, _) = await a.login('b@x.id', 'pw');
      expect(s.mustChangePassword, isTrue);
    });

    test('audit user.* dipetakan menjadi baris yang bisa dibaca', () {
      final r = AuditRow.fromApi({
        'id': '9', 'actor': 'Rina', 'action': 'user.role', 'entity_id': 'u1',
        'created_at': '2026-11-23T04:00:00Z',
        'meta': {'name': 'Budi', 'from': 'cashier', 'to': 'owner'}
      });
      expect((r.isTeam, r.title, r.detail), (true, 'Peran diubah', 'Budi · Kasir → Owner'));
      expect(AuditRow.fromApi({
        'id': '1', 'action': 'user.deactivate', 'entity_id': 'u', 'created_at': '2026-11-23T04:00:00Z',
        'meta': {'name': 'Budi'}
      }).detail, 'Budi');
    });
  });

  group('layar', () {
    testWidgets('owner: daftar tim, tambah anggota lalu kredensial sementara tampil', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();
      expect(find.text('Sari Lestari'), findsOneWidget);
      expect(find.text('Owner Kopi Sudut (Anda)'), findsOneWidget);
      expect(find.text('Tambah anggota'), findsOneWidget);

      await tester.tap(find.text('Tambah anggota'));
      await tester.pumpAndSettle();
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), 'Budi Santoso');
      await tester.enterText(fields.at(1), 'budi@kopisudut.id');
      await tester.tap(find.text('Buat akun'));
      await tester.pumpAndSettle();

      expect(find.text('Akun Budi Santoso dibuat'), findsOneWidget);
      expect(find.text('budi@kopisudut.id'), findsOneWidget);
      expect(find.text('Salin'), findsOneWidget);
      await tester.tap(find.text('Selesai'));
      await tester.pumpAndSettle();
      expect(find.text('Budi Santoso'), findsOneWidget);
      expect(find.text('Sandi sementara'), findsOneWidget);
      expect((await o.state.listTeam()).map((m) => m.name), contains('Budi Santoso'));
    });

    testWidgets('owner: validasi form tidak memanggil server', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tambah anggota'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Buat akun'));
      await tester.pump();
      expect(find.text('Nama wajib diisi.'), findsOneWidget);
      await tester.enterText(find.byType(TextField).at(0), 'Budi');
      await tester.enterText(find.byType(TextField).at(1), 'salah');
      await tester.tap(find.text('Buat akun'));
      await tester.pump();
      expect(find.text('Email tidak valid.'), findsOneWidget);
      expect(await o.state.listTeam(), hasLength(3));
    });

    testWidgets('owner: nonaktifkan anggota dari dialog ubah; akun sendiri terkunci', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Sari Lestari'));
      await tester.pumpAndSettle();
      expect(find.text('Ubah Sari Lestari'), findsOneWidget);
      await tester.tap(find.byType(Switch));
      await tester.pump();
      await tester.tap(find.text('Simpan'));
      await tester.pumpAndSettle();
      expect(find.text('Nonaktif'), findsOneWidget);
      expect((await o.state.listTeam()).firstWhere((m) => m.id == 'u-sari').active, isFalse);

      await tester.tap(find.text('Owner Kopi Sudut (Anda)'));
      await tester.pumpAndSettle();
      expect(find.text('Peran akun sendiri tidak dapat diubah.'), findsOneWidget);
      final sw = tester.widget<Switch>(find.byType(Switch));
      expect(sw.onChanged, isNull);
    });

    testWidgets('owner: reset kata sandi menampilkan kata sandi sementara baru', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sari Lestari'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Atur ulang kata sandi'));
      await tester.pumpAndSettle();
      expect(find.text('Kata sandi Sari Lestari direset'), findsOneWidget);
      expect((await o.server.login('sari@kopisudut.id', 'rahasia123').then((_) => 'ok', onError: (_) => 'ditolak')), 'ditolak');
    });

    testWidgets('tombol muat ulang di Tim dan Audit memuat data baru tanpa galat', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();
      expect(find.text('Budi'), findsNothing);
      await o.state.createMember(
          name: 'Budi', email: 'budi@kopisudut.id', role: 'cashier', password: 'sementara1');
      await tester.tap(find.byTooltip('Muat ulang'));
      await tester.pumpAndSettle();
      expect(find.text('Budi'), findsOneWidget);

      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminAudit())));
      await tester.pumpAndSettle();
      expect(find.textContaining('Anggota ditambahkan'), findsOneWidget);
      await tester.tap(find.byTooltip('Muat ulang'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Anggota ditambahkan'), findsOneWidget);
      await tester.tap(find.text('Tim'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Anggota ditambahkan'), findsOneWidget);
      await tester.tap(find.text('Stok'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Anggota ditambahkan'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('manajer hanya melihat: tidak ada tombol tambah dan baris tidak bisa dibuka', (tester) async {
      _size(tester);
      await _rigAs('dimas@kopisudut.id');
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: AdminTeam())));
      await tester.pumpAndSettle();
      expect(find.text('Sari Lestari'), findsOneWidget);
      expect(find.text('Tambah anggota'), findsNothing);
      expect(find.text('Hanya owner yang dapat mengubah tim'), findsOneWidget);
      await tester.tap(find.text('Sari Lestari'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Ubah '), findsNothing);
    });

    testWidgets('ganti kata sandi wajib: validasi, berhasil, lalu ke buka shift', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await o.state.createMember(
          name: 'Budi', email: 'budi@kopisudut.id', role: 'cashier', password: 'sementara1');
      final b = await _rigAs('budi@kopisudut.id', server: o.server, password: 'sementara1');
      expect(b.state.mustChangePassword, isTrue);

      await tester.pumpWidget(MaterialApp(
        home: const ChangePasswordScreen(forced: true),
        onGenerateRoute: (s) => MaterialPageRoute(
            builder: (_) => Scaffold(body: Text('tujuan:${s.name}')), settings: s),
      ));
      await tester.pump();
      expect(find.byType(BackButton), findsNothing);
      expect(find.text('Buat kata sandi baru'), findsOneWidget);

      Future<void> fill(String cur, String next, String again) async {
        final f = find.byType(TextField);
        await tester.enterText(f.at(0), cur);
        await tester.enterText(f.at(1), next);
        await tester.enterText(f.at(2), again);
        await tester.tap(find.text('Simpan kata sandi'));
        await tester.pumpAndSettle();
      }

      await fill('sementara1', 'pendek', 'pendek');
      expect(find.text('Kata sandi baru minimal 8 karakter.'), findsOneWidget);
      await fill('sementara1', 'baruBARU99', 'beda-beda-99');
      expect(find.text('Pengulangan kata sandi tidak sama.'), findsOneWidget);
      await fill('salah-salah', 'baruBARU99', 'baruBARU99');
      expect(find.text('kata sandi saat ini salah'), findsOneWidget);
      expect(b.state.mustChangePassword, isTrue);

      await fill('sementara1', 'baruBARU99', 'baruBARU99');
      expect(b.state.mustChangePassword, isFalse);
      expect(find.text('tujuan:${Routes.openShift}'), findsOneWidget);
    });

    testWidgets('ganti kata sandi dari profil: ada tombol kembali dan kembali setelah sukses', (tester) async {
      _size(tester);
      final o = await _rigAs('owner@kopisudut.id');
      await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (c) => Scaffold(
                body: TextButton(
                    onPressed: () => Navigator.push(
                        c, MaterialPageRoute(builder: (_) => const ChangePasswordScreen())),
                    child: const Text('buka')))),
      ));
      await tester.tap(find.text('buka'));
      await tester.pumpAndSettle();
      expect(find.byType(BackButton), findsOneWidget);
      expect(find.text('Ganti kata sandi'), findsOneWidget);
      final f = find.byType(TextField);
      await tester.enterText(f.at(0), 'rahasia123');
      await tester.enterText(f.at(1), 'barubaru12');
      await tester.enterText(f.at(2), 'barubaru12');
      await tester.tap(find.text('Simpan kata sandi'));
      await tester.pumpAndSettle();
      expect(find.text('buka'), findsOneWidget);
      expect(o.state.mustChangePassword, isFalse);
      final (s, _) = await o.server.login('owner@kopisudut.id', 'barubaru12');
      expect(s.role, 'owner');
    });
  });
}
