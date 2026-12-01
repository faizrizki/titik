-- Pajak per usaha dalam basis poin (1100 = 11%). Ditampilkan lewat GET /v1/profile.
ALTER TABLE tenants ADD COLUMN tax_bps integer NOT NULL DEFAULT 0 CHECK (tax_bps >= 0 AND tax_bps <= 10000);
