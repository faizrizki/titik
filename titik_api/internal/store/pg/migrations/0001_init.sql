-- titik: skema awal. Semua tabel bertenant membawa tenant_id.
-- Prinsip: uang = bigint rupiah; stok HANYA lewat stock_movements; ID transaksi dari klien (UUID).

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE tenants (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name       text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE branches (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES tenants(id),
  name      text NOT NULL,
  address   text NOT NULL DEFAULT ''
);
CREATE INDEX branches_tenant_idx ON branches(tenant_id);

CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id),
  branch_id     uuid REFERENCES branches(id),
  name          text NOT NULL,
  email         text NOT NULL,
  password_hash text NOT NULL,
  pin_hash      text,
  role          text NOT NULL CHECK (role IN ('owner','manager','cashier')),
  active        boolean NOT NULL DEFAULT true,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_email_uq ON users (lower(email));
CREATE INDEX users_tenant_idx ON users(tenant_id);

-- rev: kursor sinkron (delta pull). Naik setiap insert/update lewat trigger.
CREATE SEQUENCE product_rev_seq;

CREATE TABLE products (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL REFERENCES tenants(id),
  sku        text NOT NULL,
  name       text NOT NULL,
  category   text NOT NULL DEFAULT '',
  price      bigint NOT NULL CHECK (price >= 0),
  active     boolean NOT NULL DEFAULT true,
  rev        bigint NOT NULL DEFAULT nextval('product_rev_seq'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, sku)
);
CREATE INDEX products_tenant_rev_idx ON products(tenant_id, rev);

CREATE FUNCTION bump_product_rev() RETURNS trigger AS $$
BEGIN
  NEW.rev := nextval('product_rev_seq');
  RETURN NEW;
END $$ LANGUAGE plpgsql;

CREATE TRIGGER products_rev BEFORE UPDATE ON products
  FOR EACH ROW EXECUTE FUNCTION bump_product_rev();

-- Stok = SUM(delta). Tidak ada kolom stok yang bisa diubah langsung.
CREATE TABLE stock_movements (
  id         bigserial PRIMARY KEY,
  tenant_id  uuid NOT NULL REFERENCES tenants(id),
  branch_id  uuid NOT NULL REFERENCES branches(id),
  product_id uuid NOT NULL REFERENCES products(id),
  delta      integer NOT NULL CHECK (delta <> 0),
  reason     text NOT NULL CHECK (reason IN ('opening','sale','return','void','adjustment')),
  ref_id     uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX stock_movements_lookup_idx ON stock_movements(tenant_id, branch_id, product_id);

CREATE TABLE shifts (
  id           uuid PRIMARY KEY,           -- dibuat klien
  tenant_id    uuid NOT NULL REFERENCES tenants(id),
  branch_id    uuid NOT NULL REFERENCES branches(id),
  user_id      uuid NOT NULL REFERENCES users(id),
  opening_cash bigint NOT NULL CHECK (opening_cash >= 0),
  closing_cash bigint CHECK (closing_cash >= 0),
  opened_at    timestamptz NOT NULL,
  closed_at    timestamptz
);
CREATE INDEX shifts_tenant_idx ON shifts(tenant_id, branch_id, opened_at DESC);

CREATE TABLE transactions (
  id          uuid PRIMARY KEY,            -- dibuat klien (kunci idempotensi)
  tenant_id   uuid NOT NULL REFERENCES tenants(id),
  branch_id   uuid NOT NULL REFERENCES branches(id),
  shift_id    uuid NOT NULL REFERENCES shifts(id),
  user_id     uuid NOT NULL REFERENCES users(id),
  number      text NOT NULL,
  method      text NOT NULL CHECK (method IN ('cash','qris')),
  discount    bigint NOT NULL DEFAULT 0 CHECK (discount >= 0),
  total       bigint NOT NULL CHECK (total >= 0),
  paid        bigint NOT NULL DEFAULT 0 CHECK (paid >= 0),
  status      text NOT NULL DEFAULT 'paid' CHECK (status IN ('paid','voided','returned')),
  created_at  timestamptz NOT NULL,        -- waktu di perangkat
  received_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX transactions_branch_idx ON transactions(tenant_id, branch_id, created_at DESC);

CREATE TABLE transaction_lines (
  id             bigserial PRIMARY KEY,
  transaction_id uuid NOT NULL REFERENCES transactions(id),
  product_id     uuid NOT NULL REFERENCES products(id),
  qty            integer NOT NULL CHECK (qty > 0),
  unit_price     bigint NOT NULL CHECK (unit_price >= 0)
);
CREATE INDEX transaction_lines_txn_idx ON transaction_lines(transaction_id);

CREATE TABLE returns (
  id             uuid PRIMARY KEY,
  tenant_id      uuid NOT NULL REFERENCES tenants(id),
  transaction_id uuid NOT NULL REFERENCES transactions(id),
  kind           text NOT NULL CHECK (kind IN ('void','partial')),
  amount         bigint NOT NULL CHECK (amount >= 0),
  reason         text NOT NULL,
  requested_by   uuid NOT NULL REFERENCES users(id),
  approved_by    uuid NOT NULL REFERENCES users(id),
  created_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX returns_txn_idx ON returns(transaction_id);

CREATE TABLE return_lines (
  return_id  uuid NOT NULL REFERENCES returns(id),
  product_id uuid NOT NULL REFERENCES products(id),
  qty        integer NOT NULL CHECK (qty > 0),
  PRIMARY KEY (return_id, product_id)
);

-- Outbox sisi server: satu baris per operasi sinkron yang sudah diproses.
CREATE TABLE sync_ops (
  tenant_id  uuid NOT NULL REFERENCES tenants(id),
  op_id      uuid NOT NULL,
  type       text NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tenant_id, op_id)
);

CREATE TABLE audit_log (
  id         bigserial PRIMARY KEY,
  tenant_id  uuid NOT NULL REFERENCES tenants(id),
  actor_id   uuid REFERENCES users(id),
  action     text NOT NULL,
  entity     text NOT NULL,
  entity_id  text NOT NULL,
  meta       jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_log_tenant_idx ON audit_log(tenant_id, created_at DESC);
