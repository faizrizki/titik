# titik_mobile

Aplikasi kasir (POS) Flutter yang **offline-first**: semua data ada di SQLite perangkat, aksi dicatat
di antrean *outbox* dan disinkronkan ke [`titik_api`](../titik_api) bila ada jaringan.

Gambaran proyek ada di [README root](../README.md).

## Menjalankan

```bash
flutter pub get
flutter run                                             # offline penuh, data demo
flutter run --dart-define=API_BASE_URL=http://localhost:8080   # terhubung ke API
```

Akun demo untuk API: `sari@kopisudut.id` / `rahasia123` (kasir). PIN manajer `1234`.

## Struktur

```
lib/core/       harga, diskon, pajak, retur (fungsi murni), widget bersama
lib/data/       AppState, SQLite/Memory store, outbox, SyncService, adapter API (titik_api_backend.dart)
lib/features/   layar: auth, katalog, keranjang, pembayaran, riwayat, retur, shift, printer, sinkronisasi
test/           unit, widget, dan e2e (tag `e2e`, butuh --dart-define=E2E_API=...)
docs/           sinkronisasi (sync.md), rilis Android (rilis.md)
```

## Tes

```bash
flutter analyze
flutter test
flutter test test/e2e_titik_api_test.dart --dart-define=E2E_API=http://localhost:8080
```

Rilis Android bertanda tangan: lihat [docs/rilis.md](docs/rilis.md).
