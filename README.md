# titik

[![api-ci](https://github.com/faizrizki/titik/actions/workflows/api-ci.yml/badge.svg)](https://github.com/faizrizki/titik/actions/workflows/api-ci.yml)
[![mobile-ci](https://github.com/faizrizki/titik/actions/workflows/mobile-ci.yml/badge.svg)](https://github.com/faizrizki/titik/actions/workflows/mobile-ci.yml)
[![Lisensi: MIT](https://img.shields.io/badge/lisensi-MIT-blue.svg)](LICENSE)

Sistem kasir (POS) untuk UMKM yang **tetap bisa berjualan tanpa internet**. Aplikasi kasir
Flutter menyimpan semuanya di perangkat, lalu menyinkronkan ke API Go begitu jaringan kembali.

| Bagian | Isi | Teknologi |
|---|---|---|
| [`titik_mobile/`](titik_mobile) | Aplikasi kasir: katalog, keranjang, pembayaran, shift, riwayat, void/retur, struk, printer | Flutter, SQLite, outbox sinkronisasi |
| [`titik_api/`](titik_api) | Backend: autentikasi, sinkronisasi idempoten, retur, stok | Go (stdlib `net/http`), PostgreSQL / in-memory, OpenAPI |

**Demo langsung:** https://faizrizki.github.io/titik/ (jalan di peramban, data demo, tanpa server).

**Coba di Android:** unduh APK demo dari [Releases](https://github.com/faizrizki/titik/releases/tag/v1.3.0-demo) (`titik-demo-arm64.apk` untuk HP modern). Berjalan offline, tanpa server. Di layar login ada tombol sekali ketuk untuk peran Kasir, Manajer, dan Owner.

**Web admin** (owner dan manajer): Profil → Admin. Dasbor penjualan dengan rentang tanggal bebas, kelola produk (tambah, ubah, nonaktifkan, atur stok dengan riwayat), daftar transaksi dengan filter serta ekspor CSV, dan audit log. Tata letak menyesuaikan layar: menu samping di desktop, menu bawah di HP. QRIS belum didukung server (aplikasi menampilkan pesan yang jelas).

## Tampilan

<p>
  <img src="docs/screenshots/login.png" width="200" alt="Login dengan pilihan peran demo">
  <img src="docs/screenshots/katalog.png" width="200" alt="Katalog produk">
  <img src="docs/screenshots/profil.png" width="200" alt="Profil dan menu manajemen">
  <img src="docs/screenshots/ringkasan-owner.png" width="200" alt="Ringkasan penjualan 7 hari (owner)">
</p>

Web admin (desktop):

<p>
  <img src="docs/screenshots/admin-dasbor.png" width="420" alt="Dasbor admin">
  <img src="docs/screenshots/admin-produk.png" width="420" alt="Kelola produk">
  <img src="docs/screenshots/admin-transaksi.png" width="420" alt="Transaksi dengan filter dan ekspor CSV">
  <img src="docs/screenshots/admin-audit.png" width="420" alt="Audit log retur, void, dan penyesuaian stok">
  <img src="docs/screenshots/admin-tim.png" width="420" alt="Tim: owner mengelola akun anggota">
</p>

### Mode server: kasir offline lalu sinkron, owner kelola tim

Rekaman layar aplikasi yang terhubung ke API (bukan demo offline). Kiri: kasir menjual saat internet
diputus, transaksi menunggu sinkron, lalu terkirim otomatis. Kanan: owner melihat dasbor dan menambah
anggota tim dengan kata sandi sementara.

<p align="center">
  <img src="docs/screenshots/alur-kasir.gif" width="300" alt="Kasir menjual offline lalu sinkron otomatis">
  <img src="docs/screenshots/alur-admin-tim.gif" width="300" alt="Owner melihat dasbor dan menambah anggota tim">
</p>

## Yang menarik secara teknis

- **Offline-first.** Setiap aksi (buka shift, bayar, tutup shift) ditulis ke antrean *outbox* lokal
  dan dikirim ulang dengan *backoff* sampai berhasil.
- **Sinkronisasi idempoten.** Klien membuat UUID untuk setiap operasi (`op_id`). Server mencatatnya
  dalam transaksi database yang sama dengan efeknya, sehingga kirim ulang setelah jaringan putus
  tidak menggandakan transaksi.
- **Hitungan uang identik di klien dan server.** Diskon item, diskon transaksi, pajak, dan retur
  parsial bertahap memakai rumus yang sama persis. Angka acuan (total 51.504, retur bertahap
  17.603 + 16.298 + 17.603) diuji di Dart, Go, dan e2e, supaya rumus tidak diam-diam menyimpang.
- **Retur aman dari balapan.** Baris transaksi dikunci sebelum dibaca, jadi dua retur bersamaan tidak
  bisa melebihi nilai transaksi. Retur butuh PIN manajer dan tercatat di audit log.
- **Sesi.** Access token JWT berumur pendek, refresh token buram dengan rotasi dan deteksi pemakaian
  ulang (terdeteksi, semua sesi dicabut). Hash kata sandi PBKDF2.
- **Isolasi tenant.** `tenant_id` selalu diambil dari token, tidak pernah dari body.
- **Kontrak API** ada di [`titik_api/openapi/openapi.yaml`](titik_api/openapi/openapi.yaml) dan di-lint di CI.

## Menjalankan

Prasyarat: Go 1.24+, Flutter 3.32+.

```bash
# 1) API (data di memori, akun demo otomatis), http://localhost:8080
cd titik_api && go run ./cmd/api

# 2) Aplikasi, terhubung ke API
cd titik_mobile && flutter run --dart-define=API_BASE_URL=http://localhost:8080
# Tanpa --dart-define, aplikasi jalan sepenuhnya offline dengan data demo.
```

### Demo mode server dari laptop (2 perintah)

Demo live di GitHub Pages berjalan offline. Untuk mencoba alur server yang lengkap (sinkron,
dasbor lintas perangkat, tim dan hak akses), jalankan di laptop. Tanpa hosting dan tanpa biaya:

```bash
# 1) API di http://localhost:8080 (data di memori, akun demo otomatis)
cd titik_api && go run ./cmd/api

# 2) Aplikasi web di port 3000, terhubung ke API (buka http://localhost:3000)
cd titik_mobile && flutter run -d chrome --web-port 3000 --dart-define=API_BASE_URL=http://localhost:8080
```

Port web harus **3000** karena itu asal (CORS) yang diizinkan API secara bawaan; untuk port lain set
`CORS_ORIGIN`. Masuk dengan `sari@kopisudut.id` (kasir) atau `owner@kopisudut.id`, kata sandi
`rahasia123`. Data hilang saat API dihentikan. Coba matikan jaringan (DevTools, Network, Offline)
lalu bayar: transaksi masuk antrean dan terkirim saat jaringan kembali.

Cara lain menjalankan API (Docker, server sendiri, tunnel): [titik_api/DEPLOY.md](titik_api/DEPLOY.md).

Di HP Android lewat USB: `adb reverse tcp:8080 tcp:8080`, lalu pakai alamat `http://localhost:8080`.

Akun demo (kata sandi `rahasia123`): `sari@kopisudut.id` (kasir), `dimas@kopisudut.id` (manajer),
`owner@kopisudut.id`. PIN manajer: `1234`. Semuanya data fiktif untuk demo.

## Tes

```bash
cd titik_api && go test ./...                      # domain, handler, (+ Postgres bila TEST_DATABASE_URL di-set)
cd titik_mobile && flutter test                    # unit + widget
cd titik_mobile && flutter test test/e2e_titik_api_test.dart --dart-define=E2E_API=http://localhost:8080
```

CI (GitHub Actions) menjalankan semuanya: `go vet`, `go test -race` dengan PostgreSQL 16, lint OpenAPI,
build image Docker, `flutter analyze`, `flutter test`, dan tes e2e aplikasi terhadap API sungguhan.

## Kesesuaian dengan PRD

Proyek ini dibangun dari PRD "POS UMKM (Web + Mobile)". Ringkasnya:

| Area | Status | Catatan |
|---|---|---|
| Kasir: katalog, keranjang, diskon, pajak, tunai | Selesai | Jalan offline penuh |
| Shift, void, retur (PIN manajer) | Selesai | Retur dihitung server, rumus sama dengan aplikasi |
| Sinkronisasi offline-first | Selesai | Outbox + operasi idempoten |
| Admin: dasbor, produk, transaksi, CSV | Selesai | Dasbor membaca transaksi semua perangkat bila terhubung ke server |
| Peran dan isolasi tenant | Selesai | Kasir, manajer, owner; `tenant_id` dari token |
| Autentikasi aman | Selesai | JWT pendek, refresh token berputar, pembatas login |
| QRIS | Simulasi | Pembayaran nyata butuh akun merchant dan server publik |
| Audit log (layar) | Selesai | Retur/void disetujui dan penyesuaian stok; demo menampilkan dari satu perangkat |
| Ekspor PDF laporan penjualan | Selesai | Dari layar Ringkasan penjualan (manajer/owner), dibagikan lewat share sheet atau diunduh di web |
| Tim dan hak akses | Selesai | Owner menambah, mengubah peran, menonaktifkan, dan mereset akun; kata sandi sementara wajib diganti; akun nonaktif ditolak seketika; tercatat di audit log. Demo: tim hanya di perangkat itu |
| Penyesuaian stok dan riwayat pergerakan | Selesai | Owner/manajer, alasan wajib, tercatat di audit log server |

**Web admin memakai Flutter, bukan Next.js.** PRD membayangkan web dan mobile terpisah. Di sini
keduanya satu basis kode Flutter: layar admin yang sama tampil sebagai menu samping di desktop dan
menu bawah di HP. Alasannya: satu set logika (uang, sinkronisasi, peran) yang diuji sekali, dan demo
web publik jalan tanpa server. Konsekuensinya, SEO dan SSR tidak tersedia, yang memang tidak
dibutuhkan untuk aplikasi kasir di balik login.

**Demo vs server.** Demo publik berjalan sepenuhnya di perangkat (satu perangkat, data fiktif).
Fitur lintas perangkat, seperti dasbor manajer yang menggabungkan penjualan semua kasir, hanya aktif
bila aplikasi dibangun dengan `API_BASE_URL` dan API berjalan.

## Peta jalan

- [x] Aplikasi kasir offline-first, sinkronisasi, shift, void/retur
- [x] API Go + PostgreSQL, refresh token, retur dengan formula sama dengan aplikasi
- [x] CI untuk API dan aplikasi
- [x] Demo web publik: https://faizrizki.github.io/titik/ (offline, data demo) dan APK demo di Releases
- [x] Ringkasan penjualan per peran (manajer: hari ini, owner: 7 hari)
- [ ] API yang di-host publik (layanan gratis tanpa kartu belum ditemukan; lihat [DEPLOY.md](titik_api/DEPLOY.md))
- [x] Web admin: dasbor penjualan dan kelola produk (di aplikasi yang sama, jalan di demo offline)
- [x] Web admin: transaksi dengan filter dan ekspor CSV
- [x] Dasbor owner/manajer membaca transaksi semua perangkat lewat server (`GET /v1/transactions?since_rev=`)
- [x] Penyesuaian stok manual dengan alasan dan riwayat pergerakan stok (peringatan stok rendah sudah ada di daftar produk)
- [x] Web admin: layar audit log (retur/void disetujui, penyesuaian stok)
- [x] Web admin: tim dan akses (owner mengelola akun, kata sandi sementara, nonaktifkan seketika)
- [ ] QRIS (Midtrans/Xendit)
- [x] Validasi pajak sesuai tarif tenant di server; kasir hanya membaca transaksinya sendiri
- [x] Nomor transaksi unik lintas perangkat (TRX-K7Q-0042: kode perangkat + urutan; demo tetap TRX-0042)

## Lisensi

[MIT](LICENSE) © 2026 Muhammad Rizki
