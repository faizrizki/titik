package pg

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"

	"github.com/titik-pos/titik-api/internal/auth"
)

const (
	SeedTenantID = "11111111-1111-4111-8111-111111111111"
	SeedBranchID = "22222222-2222-4222-8222-222222222222"
)

// Seed mengisi data demo yang sama dengan prototipe. Aman dipanggil berulang.
// Kata sandi demo: rahasia123, PIN manajer/owner: 1234. JANGAN dipakai di produksi.
func (s *Store) Seed(ctx context.Context) error {
	pw, err := auth.Hash("rahasia123")
	if err != nil {
		return err
	}
	pin, err := auth.Hash("1234")
	if err != nil {
		return err
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx) //nolint:errcheck

	if _, err := tx.Exec(ctx, `INSERT INTO tenants (id, name) VALUES ($1,'Kopi Sudut') ON CONFLICT DO NOTHING`, SeedTenantID); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO branches (id, tenant_id, name, address)
		VALUES ($1,$2,'Sudut Dipatiukur','Jl. Dipati Ukur') ON CONFLICT DO NOTHING`, SeedBranchID, SeedTenantID); err != nil {
		return err
	}
	users := []struct{ name, email, role, pin string }{
		{"Sari Lestari", "sari@kopisudut.id", "cashier", ""},
		{"Dimas Prakoso", "dimas@kopisudut.id", "manager", pin},
		{"Rina Owner", "owner@kopisudut.id", "owner", pin},
	}
	for _, u := range users {
		var pinArg any
		if u.pin != "" {
			pinArg = u.pin
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO users (tenant_id, branch_id, name, email, password_hash, pin_hash, role)
			VALUES ($1,$2,$3,$4,$5,$6,$7) ON CONFLICT DO NOTHING`,
			SeedTenantID, SeedBranchID, u.name, u.email, pw, pinArg, u.role); err != nil {
			return err
		}
	}
	prods := []struct {
		sku, name, cat string
		price          int64
		stock          int
	}{
		{"KOP-001", "Kopi susu gula aren", "Kopi", 18000, 42},
		{"KOP-002", "Americano", "Kopi", 15000, 38},
		{"KOP-003", "Cappuccino", "Kopi", 22000, 5},
		{"NON-001", "Matcha latte", "Non-kopi", 24000, 3},
		{"NON-002", "Es teh lemon", "Non-kopi", 12000, 25},
		{"MKN-001", "Croissant butter", "Makanan", 20000, 12},
		{"MKN-002", "Roti bakar cokelat", "Makanan", 16000, 9},
	}
	for _, p := range prods {
		var id string
		err := tx.QueryRow(ctx, `
			INSERT INTO products (tenant_id, sku, name, category, price)
			VALUES ($1,$2,$3,$4,$5) ON CONFLICT (tenant_id, sku) DO NOTHING RETURNING id::text`,
			SeedTenantID, p.sku, p.name, p.cat, p.price).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			continue // produk sudah ada: lewati stok awal agar tidak ganda
		}
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO stock_movements (tenant_id, branch_id, product_id, delta, reason)
			VALUES ($1,$2,$3,$4,'opening')`, SeedTenantID, SeedBranchID, id, p.stock); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}
