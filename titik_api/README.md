# titik API (Go)

Backend POS UMKM offline-first. Melayani aplikasi kasir Flutter dan web admin Next.js.
Kontrak ada di `openapi/openapi.yaml` (sumber kebenaran).

## Menjalankan

Pertama kali (mengunduh dependensi, membuat `go.sum`):

```bash
go mod tidy
```

Tanpa database (data di memori, akun demo otomatis):

```bash
go run ./cmd/api            # http://localhost:8080
```

Dengan PostgreSQL:

```bash
docker compose up -d db
cp .env.example .env        # lalu export isinya, atau set env sendiri
export DATABASE_URL=postgres://titik:titik@localhost:5432/titik?sslmode=disable
export JWT_SECRET=$(openssl rand -base64 48)
export SEED_DEMO=true
go run ./cmd/api            # migrasi jalan otomatis saat start
```

Semuanya sekaligus: `docker compose up --build`.

Akun demo (hanya bila SEED_DEMO=true): `sari@kopisudut.id` (kasir), `dimas@kopisudut.id` (manajer),
`owner@kopisudut.id`, kata sandi `rahasia123`, PIN manajer/owner `1234`.

Tes: `go test -race ./...`. Tes integrasi PostgreSQL jalan bila `TEST_DATABASE_URL` di-set (CI sudah mengaturnya).

## Mencoba cepat

```bash
TOKEN=$(curl -s localhost:8080/v1/auth/login -d '{"email":"sari@kopisudut.id","password":"rahasia123"}' | jq -r .access_token)
curl -s -H "Authorization: Bearer $TOKEN" localhost:8080/v1/sync/pull | jq
```

## Struktur

```
cmd/api/                 main: konfigurasi env, graceful shutdown
internal/domain/         aturan bisnis murni (total, validasi, rencana retur). Tanpa I/O.
internal/auth/           token HS256 + hash PBKDF2 (stdlib)
internal/api/            handler HTTP, middleware, RBAC, rate limit
internal/store/          interface Store
internal/store/mem/      implementasi in-memory (dev & test)
internal/store/pg/       implementasi PostgreSQL (pgx) + migrations/*.sql
openapi/openapi.yaml     kontrak API
```

## Keputusan desain

- **Offline-first / sinkron:** klien membuat UUID untuk shift, transaksi, dan setiap operasi (`op_id`).
  `POST /v1/sync/push` mencatat `op_id` di `sync_ops` dalam transaksi DB yang sama dengan efeknya,
  jadi kirim ulang setelah jaringan putus menghasilkan `duplicate`, bukan transaksi ganda.
  Operasi yang gagal ikut di-rollback sehingga aman dicoba ulang (`retryable`).
- **Stok** hanya berubah lewat `stock_movements` (sale, return, void, opening, adjustment). Stok = `SUM(delta)`.
  Penjualan offline boleh membuat stok negatif; itu sinyal untuk ditinjau, bukan alasan menolak uang yang sudah diterima.
- **Uang** `bigint` rupiah. Total dihitung ulang di server; diskon dan uang diterima divalidasi.
- **Tenant:** `tenant_id` diambil dari token, bukan dari body. Setiap query dibatasi tenant.
  Produk yang dijual harus milik tenant pemanggil.
- **Retur/void** butuh PIN owner/manajer, nilai dihitung server, baris transaksi dikunci (`FOR UPDATE`)
  supaya dua retur bersamaan tidak melebihi nilai transaksi, dan tercatat di `audit_log`.
- **Delta pull** memakai `rev` (sequence + trigger), bukan timestamp, agar tidak ada perubahan yang terlewat.
- **Keamanan dasar:** body dibatasi 1 MiB dan JSON menolak field asing, rate limit login/PIN (per instance),
  verifikasi kata sandi tetap berjalan untuk email tak dikenal (tidak membocorkan keberadaan akun).

## Menyambungkan Flutter

1. Hasilkan klien Dart dari `openapi/openapi.yaml` (openapi-generator, `dart-dio`).
2. Emulator Android mengakses host lewat `http://10.0.2.2:8080`.
3. Ganti `AppState` di aplikasi dengan repository Drift + outbox. Tiap aksi (buka shift, bayar, tutup shift)
   menulis baris outbox berisi `op_id` UUID; worker mengirim batch ke `/v1/sync/push` berurutan.
4. `GET /v1/sync/pull?since_rev=<rev terakhir>` memperbarui katalog dan stok lokal.

## Status verifikasi

- Teruji otomatis di sini: logika domain, token/hash, seluruh handler (login, RBAC, idempotensi sinkron,
  penolakan data salah, retur dengan PIN, isolasi tenant) terhadap store in-memory.
- Lapisan PostgreSQL (`internal/store/pg`) lolos pengecekan tipe tetapi **belum dijalankan** terhadap database
  sungguhan di lingkungan pembuatnya. Tes integrasinya ada; jalankan `docker compose up -d db` lalu
  `TEST_DATABASE_URL=... go test ./internal/store/pg` dan laporkan bila ada error SQL.

## Belum ada (sengaja)

Refresh token, reset kata sandi, pembayaran QRIS (webhook Midtrans/Xendit), laporan/agregasi untuk web admin,
manajemen tim, audit log API, rate limit terdistribusi (Redis), dan observabilitas (Sentry/metrics).
