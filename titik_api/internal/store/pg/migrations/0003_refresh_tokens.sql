-- Refresh token opak. Yang disimpan hanya hash SHA-256; token asli hanya ada di perangkat.
-- Rotasi: setiap pemakaian mencabut token lama; pemakaian ulang token tercabut = indikasi pencurian.
CREATE TABLE refresh_tokens (
  token_hash text PRIMARY KEY,
  user_id    uuid NOT NULL REFERENCES users(id),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX refresh_tokens_user_idx ON refresh_tokens(user_id);
