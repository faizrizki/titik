# Deploy API demo gratis (Northflank)

API berjalan tanpa database (store in-memory + akun demo). Data kembali bersih tiap proses start,
dan rahasia JWT diacak tiap start, jadi sesi login ikut hilang saat restart.

Catatan: paket gratis penyedia hosting sering berubah. Cek syaratnya di northflank.com sebelum mendaftar.

1. Daftar di https://northflank.com (akun GitHub). Kalau pendaftaran meminta kartu, berhenti.
2. Buat project baru, lalu **Create new -> Service -> Combined** (build + deploy).
3. **Repository:** hubungkan GitHub, pilih `faizrizki/titik`, branch `main`.
4. **Build:** tipe Dockerfile, *Dockerfile location* `/titik_api/Dockerfile`, *Build context* `/titik_api`.
5. **Networking:** port `8080`, protokol HTTP, **publik** (Northflank memberi alamat `https://...code.run`).
6. **Environment variables (runtime):**
   - `CORS_ORIGIN` = `https://faizrizki.github.io,http://localhost:3000`
   - jangan isi `DATABASE_URL` dan `JWT_SECRET`.
7. **Resources:** pilih ukuran terkecil yang gratis (1 instance).
8. Cek `https://<alamat>/healthz` (harus `{"status":"ok"}`).
9. Di GitHub repo: Settings -> Secrets and variables -> Actions -> Variables, buat
   `DEMO_API_BASE_URL` = `https://<alamat>`, lalu jalankan ulang workflow `pages`.
