-- Diskon per baris dan pajak, agar retur sebagian bisa dihitung proporsional
-- (sama dengan aplikasi). Baris lama: diskon item 0, pajak 0.
ALTER TABLE transactions      ADD COLUMN tax           bigint NOT NULL DEFAULT 0 CHECK (tax >= 0);
ALTER TABLE transaction_lines ADD COLUMN line_discount bigint NOT NULL DEFAULT 0 CHECK (line_discount >= 0);
