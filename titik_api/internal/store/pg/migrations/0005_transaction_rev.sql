-- rev: kursor sinkron transaksi (delta pull untuk web admin / dasbor).
-- Naik saat transaksi dibuat dan setiap kali barisnya berubah (void/retur
-- mengubah status), sehingga perangkat lain ikut menerima perubahannya.
CREATE SEQUENCE transaction_rev_seq;

ALTER TABLE transactions
  ADD COLUMN rev bigint NOT NULL DEFAULT nextval('transaction_rev_seq');

CREATE INDEX transactions_tenant_branch_rev_idx ON transactions (tenant_id, branch_id, rev);

CREATE FUNCTION bump_transaction_rev() RETURNS trigger AS $$
BEGIN
  NEW.rev := nextval('transaction_rev_seq');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER transactions_rev BEFORE UPDATE ON transactions
  FOR EACH ROW EXECUTE FUNCTION bump_transaction_rev();
