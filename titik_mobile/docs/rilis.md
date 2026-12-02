# Rilis aplikasi Android

Build rilis ditandatangani dengan **keystore milik Anda**. Keystore tidak ada di repo dan tidak
boleh ada di repo (`*.jks`, `key.properties` sudah diabaikan git).

> **Cadangkan keystore dan kata sandinya di tempat aman (mis. pengelola kata sandi).**
> Kalau hilang, aplikasi yang sudah terpasang atau terbit di Play Store tidak bisa diperbarui lagi
> dengan tanda tangan yang sama.

## 1. Buat keystore (sekali saja)

Di Windows, `keytool` ada di JDK bawaan Android Studio
(`C:\Program Files\Android\Android Studio\jbr\bin\keytool.exe`).

```bash
keytool -genkeypair -v -keystore titik-release.jks -alias titik \
  -keyalg RSA -keysize 2048 -validity 10000
```

Simpan `titik-release.jks` di luar repo. Catat kata sandi keystore, alias, dan kata sandi kunci.

## 2. Build lokal (opsional)

Buat `titik_mobile/android/key.properties` (diabaikan git):

```properties
storeFile=C:/jalur/aman/titik-release.jks
storePassword=...
keyAlias=titik
keyPassword=...
```

```bash
cd titik_mobile
flutter build appbundle --release --dart-define=API_BASE_URL=https://api.contoh.id
flutter build apk --release --dart-define=API_BASE_URL=https://api.contoh.id
```

Tanpa `key.properties`, build rilis jatuh ke kunci **debug** dan hasilnya tidak boleh
didistribusikan.

Alamat API rilis wajib `https://`: izin `http://` hanya ada di build debug.

## 3. Build di GitHub Actions

Workflow `mobile-release` (`.github/workflows/mobile-release.yml`) membangun AAB dan APK
bertanda tangan, lalu menyimpannya sebagai artifact (30 hari). Ia **tidak** mengunggah ke Play Store.

Isi di *Settings → Secrets and variables → Actions*:

| Jenis | Nama | Isi |
|---|---|---|
| Secret | `ANDROID_KEYSTORE_BASE64` | keystore dalam base64 (lihat di bawah) |
| Secret | `ANDROID_KEYSTORE_PASSWORD` | kata sandi keystore |
| Secret | `ANDROID_KEY_ALIAS` | alias kunci (mis. `titik`) |
| Secret | `ANDROID_KEY_PASSWORD` | kata sandi kunci |
| Secret | `SENTRY_DSN` | opsional; kosong = tanpa pelaporan galat |
| Variable | `API_BASE_URL` | alamat API produksi, wajib `https://...` |

Mengubah keystore menjadi base64:

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes("C:\jalur\aman\titik-release.jks")) | Set-Clipboard
```

Menjalankan: buat tag `mobile-v1.0.0` (`git tag mobile-v1.0.0 && git push origin mobile-v1.0.0`) atau
jalankan manual dari tab *Actions*. Nama versi diambil dari tag; nomor build dari nomor run.

Workflow gagal cepat bila ada secret yang kosong atau `API_BASE_URL` bukan `https`, dan gagal bila
APK ternyata ditandatangani kunci debug.

## Yang belum ada

- Unggah otomatis ke Play Store (butuh akun layanan Google Play).
- Build iOS.
