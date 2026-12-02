# Deploy API demo gratis (Zeabur)

API berjalan tanpa database (store in-memory + akun demo). Data kembali bersih tiap proses start.
Paket gratis Zeabur tidak meminta kartu dan menidurkan layanan saat sepi; saat bangun, proses mulai
ulang sehingga data demo dan sesi login ikut kembali ke awal (rahasia JWT diacak tiap start).

1. Buka https://zeabur.com, daftar dengan akun GitHub.
2. Buat project baru, **Deploy service -> GitHub -> repo `titik`**.
3. Di service itu, tab **Settings -> Root Directory**: isi `titik_api` (Dockerfile ada di sana).
4. Tab **Variables**: tambahkan
   - `CORS_ORIGIN` = `https://faizrizki.github.io,http://localhost:3000`
   - jangan isi `DATABASE_URL` dan `JWT_SECRET`.
5. Tab **Networking**: **Generate Domain**, mis. `titik-api.zeabur.app`.
6. Cek `https://<domain>/healthz` (harus `{"status":"ok"}`).
7. Di GitHub repo: Settings -> Secrets and variables -> Actions -> Variables, buat
   `DEMO_API_BASE_URL` = `https://<domain>`, lalu jalankan ulang workflow `pages`.
