# Menjalankan dan men-deploy API

Dokumen ini menjelaskan cara menjalankan API sendiri. Demo publik di GitHub Pages
**tidak memakai API ini**: ia berjalan offline dengan server simulasi di dalam aplikasi.
API belum di-host publik karena layanan hosting gratis yang dicoba (Render, Northflank, Zeabur)
meminta kartu atau sudah tutup.

## Variabel lingkungan

| Variabel | Default | Keterangan |
|---|---|---|
| `PORT` | `8080` | Port HTTP |
| `DATABASE_URL` | kosong | DSN PostgreSQL. Kosong = store di memori (data hilang saat restart) |
| `JWT_SECRET` | kosong | Wajib saat memakai database, min. 32 karakter. Kosong di mode memori = diacak tiap start |
| `CORS_ORIGIN` | `http://localhost:3000` | Origin yang diizinkan, pisahkan dengan koma |
| `AUTO_MIGRATE` | `true` | Jalankan migrasi saat start (hanya dengan database) |
| `SEED_DEMO` | `false` | Isi akun dan katalog demo (hanya dengan database) |

## Opsi 1: lokal tanpa database

```bash
cd titik_api && go run ./cmd/api      # http://localhost:8080, akun demo otomatis
curl http://localhost:8080/healthz    # {"status":"ok"}
```

## Opsi 2: Docker Compose dengan PostgreSQL

```bash
cd titik_api && docker compose up --build
```

## Opsi 3: server sendiri (VPS atau PC di rumah)

```bash
docker build -t titik-api titik_api
docker run -p 8080:8080 \
  -e DATABASE_URL='postgres://user:pass@host:5432/titik?sslmode=require' \
  -e JWT_SECRET="$(openssl rand -hex 32)" \
  -e CORS_ORIGIN='https://faizrizki.github.io' \
  titik-api
```

Untuk membuka PC sendiri ke internet tanpa membuka port, bisa dipakai Cloudflare Tunnel
(`cloudflared tunnel --url http://localhost:8080`). API hanya hidup selama PC menyala.

## Menghubungkan demo web ke API

Di GitHub: Settings → Secrets and variables → Actions → Variables, buat `DEMO_API_BASE_URL`
berisi alamat API (HTTPS), lalu jalankan ulang workflow `pages`. Pastikan `CORS_ORIGIN`
memuat `https://faizrizki.github.io`. Jika variabel kosong, demo kembali ke mode offline.
