-- Kata sandi sementara dari owner: klien meminta pengguna menggantinya saat masuk.
ALTER TABLE users ADD COLUMN must_change_password boolean NOT NULL DEFAULT false;
