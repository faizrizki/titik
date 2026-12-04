import 'package:flutter/foundation.dart' show kIsWeb;

import 'core/printer_service.dart';
import 'data/app_state.dart';
import 'data/backend.dart';
import 'data/demo_backend.dart';
import 'data/demo_seed.dart';
import 'data/local_store.dart';
import 'data/titik_api_backend.dart';
import 'data/sync_service.dart';

/// Alamat titik_api, mis. `--dart-define=API_BASE_URL=http://10.0.2.2:8080`
/// (10.0.2.2 = localhost PC dari emulator Android).
/// Kosong = server simulasi di dalam aplikasi (mode demo).
const apiBaseUrl = String.fromEnvironment('API_BASE_URL');

/// Merakit database lokal, backend, dan worker sinkronisasi.
Future<void> bootstrap() async {
  final tokens = SecureTokenStore();
  // Web: SQLite tidak tersedia di browser, data disimpan di memori dan disalin ke
  // penyimpanan peramban (bertahan setelah reload). Perangkat Android memakai SQLite.
  final LocalStore store = kIsWeb ? PersistentMemoryStore() : SqliteStore();
  final state = AppState(store: store, tokens: tokens);
  AppState.I = state;

  final SyncApi api;
  if (apiBaseUrl.isEmpty) {
    AppState.demoMode = true;
    final demo = DemoBackend();
    api = demo;
    // Riwayat penjualan contoh (7 hari) pada login pertama, agar ringkasan tidak kosong.
    AppState.demoSeeder = (s) async {
      final sess = s.session;
      if (sess == null) return;
      final h = generateDemoHistory(
        now: s.now(),
        products: demo.catalog,
        branchId: sess.branchId,
        cashierId: 'u-sari',
        cashierName: 'Sari Lestari',
        approverId: 'u-dimas',
        approverName: 'Dimas Prakoso',
        taxBps: sess.taxBps,
      );
      demo.registerHistory(h);
      await s.importDemoHistory(h);
    };
    state
      ..auth = demo
      ..gateway = demo
      ..catalogAdmin = demo
      ..team = demo
      ..account = demo;
  } else {
    final http = TitikApiBackend(baseUrl: apiBaseUrl, tokens: tokens);
    api = http;
    state
      ..auth = http
      ..gateway = http
      ..returns = http
      ..catalogAdmin = http
      ..team = http
      ..account = http;
  }

  await state.init();
  if (AppState.demoMode) {
    final demo = api as DemoBackend;
    demo.registerSynced(state.txns, state.shifts, state.refunds);
    demo.registerCatalog(state.products);
  }
  final sync = SyncService(state: state, api: api, probe: PlatformConnectivity());
  state.sync = sync;
  sync.addListener(state.touch);
  try {
    await PrinterService.I.load();
  } catch (_) {
    // Pengaturan printer opsional; jangan menggagalkan startup.
  }
  await sync.start();
}
