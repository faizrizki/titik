-- Catatan dan pelaku untuk pergerakan stok (penyesuaian manual).
ALTER TABLE stock_movements
  ADD COLUMN note       text NOT NULL DEFAULT '',
  ADD COLUMN created_by uuid REFERENCES users(id);
