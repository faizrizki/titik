// Package pg: implementasi Store di atas PostgreSQL (pgx v5).
package pg

import (
	"context"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

//go:embed migrations/*.sql
var migrationFS embed.FS

type Store struct{ pool *pgxpool.Pool }

var _ store.Store = (*Store)(nil)

func Open(ctx context.Context, dsn string) (*Store, error) {
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		return nil, err
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, err
	}
	return &Store{pool: pool}, nil
}

func (s *Store) Close()                         { s.pool.Close() }
func (s *Store) Ping(ctx context.Context) error { return s.pool.Ping(ctx) }

// q dipenuhi oleh pool maupun transaksi.
type q interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
}

// Migrate menjalankan file migrations/*.sql yang belum tercatat, berurutan.
func (s *Store) Migrate(ctx context.Context) error {
	if _, err := s.pool.Exec(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())`); err != nil {
		return err
	}
	entries, err := migrationFS.ReadDir("migrations")
	if err != nil {
		return err
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		names = append(names, e.Name())
	}
	sort.Strings(names)
	for _, name := range names {
		if err := s.applyMigration(ctx, name); err != nil {
			return fmt.Errorf("migrasi %s: %w", name, err)
		}
	}
	return nil
}

func (s *Store) applyMigration(ctx context.Context, name string) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	// Cegah dua instance migrasi bersamaan.
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(727274)`); err != nil {
		return err
	}
	var done bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE version=$1)`, name).Scan(&done); err != nil {
		return err
	}
	if done {
		return nil
	}
	sqlText, err := migrationFS.ReadFile("migrations/" + name)
	if err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, string(sqlText)); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `INSERT INTO schema_migrations(version) VALUES ($1)`, name); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func isUniqueViolation(err error) bool {
	var pe *pgconn.PgError
	return errors.As(err, &pe) && pe.Code == "23505"
}

// ---------- user ----------

func (s *Store) UserByEmail(ctx context.Context, email string) (domain.User, error) {
	var u domain.User
	var role string
	err := s.pool.QueryRow(ctx, `
		SELECT id::text, tenant_id::text, COALESCE(branch_id::text,''), name, email, role,
		       password_hash, COALESCE(pin_hash,''), must_change_password
		FROM users WHERE lower(email) = lower($1) AND active`, email).
		Scan(&u.ID, &u.TenantID, &u.BranchID, &u.Name, &u.Email, &role, &u.PasswordHash, &u.PinHash, &u.MustChangePassword)
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.User{}, store.ErrNotFound
	}
	u.Role = domain.Role(role)
	return u, err
}

func (s *Store) UserByID(ctx context.Context, id string) (domain.User, error) {
	var u domain.User
	var role string
	err := s.pool.QueryRow(ctx, `
		SELECT id::text, tenant_id::text, COALESCE(branch_id::text,''), name, email, role,
		       password_hash, COALESCE(pin_hash,''), must_change_password
		FROM users WHERE id = $1 AND active`, id).
		Scan(&u.ID, &u.TenantID, &u.BranchID, &u.Name, &u.Email, &role, &u.PasswordHash, &u.PinHash, &u.MustChangePassword)
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.User{}, store.ErrNotFound
	}
	u.Role = domain.Role(role)
	return u, err
}

const userCols = `id::text, tenant_id::text, COALESCE(branch_id::text,''), name, email, role,
	password_hash, COALESCE(pin_hash,''), NOT active, must_change_password`

func scanUser(row pgx.Row) (domain.User, error) {
	var u domain.User
	var role string
	err := row.Scan(&u.ID, &u.TenantID, &u.BranchID, &u.Name, &u.Email, &role, &u.PasswordHash,
		&u.PinHash, &u.Disabled, &u.MustChangePassword)
	u.Role = domain.Role(role)
	return u, err
}

func auditTx(ctx context.Context, tx pgx.Tx, tenant, actor, action, entity, entityID string, meta map[string]any) error {
	b, _ := json.Marshal(meta)
	_, err := tx.Exec(ctx, `
		INSERT INTO audit_log (tenant_id, actor_id, action, entity, entity_id, meta)
		VALUES ($1,NULLIF($2,'')::uuid,$3,$4,$5,$6::jsonb)`, tenant, actor, action, entity, entityID, string(b))
	return err
}

func (s *Store) ListUsers(ctx context.Context, tenantID string) ([]domain.User, error) {
	rows, err := s.pool.Query(ctx, `SELECT `+userCols+` FROM users WHERE tenant_id = $1
		ORDER BY lower(name), id`, tenantID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []domain.User{}
	for rows.Next() {
		u, err := scanUser(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

func (s *Store) CreateUser(ctx context.Context, actorID string, u domain.User) (domain.User, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return domain.User{}, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	var pin any
	if u.PinHash != "" {
		pin = u.PinHash
	}
	var branch any
	if u.BranchID != "" {
		branch = u.BranchID
	}
	row := tx.QueryRow(ctx, `
		INSERT INTO users (tenant_id, branch_id, name, email, password_hash, pin_hash, role, must_change_password)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8) RETURNING `+userCols,
		u.TenantID, branch, u.Name, u.Email, u.PasswordHash, pin, string(u.Role), u.MustChangePassword)
	nu, err := scanUser(row)
	if isUniqueViolation(err) {
		return domain.User{}, store.ErrConflict
	}
	if err != nil {
		return domain.User{}, err
	}
	if err := auditTx(ctx, tx, u.TenantID, actorID, "user.create", "user", nu.ID, map[string]any{
		"name": nu.Name, "email": nu.Email, "role": string(nu.Role)}); err != nil {
		return domain.User{}, err
	}
	return nu, tx.Commit(ctx)
}

func (s *Store) UpdateUser(ctx context.Context, tenantID, actorID, id string, p store.UserPatch) (domain.User, error) {
	if !domain.IsUUID(id) {
		return domain.User{}, store.ErrNotFound
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return domain.User{}, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	// Kunci semua owner tenant agar dua perubahan serentak tidak sama-sama lolos
	// pemeriksaan "minimal satu owner aktif".
	if _, err := tx.Exec(ctx, `SELECT 1 FROM users WHERE tenant_id = $1 AND role = 'owner' FOR UPDATE`, tenantID); err != nil {
		return domain.User{}, err
	}
	u, err := scanUser(tx.QueryRow(ctx, `SELECT `+userCols+` FROM users WHERE id = $1 AND tenant_id = $2 FOR UPDATE`, id, tenantID))
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.User{}, store.ErrNotFound
	}
	if err != nil {
		return domain.User{}, err
	}
	var owners int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM users WHERE tenant_id = $1 AND role = 'owner' AND active AND id <> $2`,
		tenantID, id).Scan(&owners); err != nil {
		return domain.User{}, err
	}
	nu, events, err := store.ApplyUserPatch(actorID, u, p, owners)
	if err != nil {
		return domain.User{}, err
	}
	var pin any
	if nu.PinHash != "" {
		pin = nu.PinHash
	}
	if _, err := tx.Exec(ctx, `
		UPDATE users SET name=$2, role=$3, active=$4, password_hash=$5, pin_hash=$6, must_change_password=$7
		WHERE id = $1`, id, nu.Name, string(nu.Role), !nu.Disabled, nu.PasswordHash, pin, nu.MustChangePassword); err != nil {
		return domain.User{}, err
	}
	for _, e := range events {
		if err := auditTx(ctx, tx, tenantID, actorID, e.Action, "user", id, e.Meta); err != nil {
			return domain.User{}, err
		}
	}
	return nu, tx.Commit(ctx)
}

func (s *Store) ChangePassword(ctx context.Context, userID, hash string) error {
	tag, err := s.pool.Exec(ctx, `UPDATE users SET password_hash = $2, must_change_password = false WHERE id = $1 AND active`, userID, hash)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return store.ErrNotFound
	}
	return nil
}

func (s *Store) SaveRefresh(ctx context.Context, userID, hash string, expires time.Time) error {
	_, err := s.pool.Exec(ctx,
		`INSERT INTO refresh_tokens (token_hash, user_id, expires_at) VALUES ($1,$2,$3)`, hash, userID, expires)
	return err
}

// UseRefresh mencabut token secara atomik (hanya satu pemanggil yang menang).
func (s *Store) UseRefresh(ctx context.Context, hash string, now time.Time) (string, error) {
	var uid string
	err := s.pool.QueryRow(ctx, `
		UPDATE refresh_tokens SET revoked_at = $2
		WHERE token_hash = $1 AND revoked_at IS NULL AND expires_at > $2
		RETURNING user_id::text`, hash, now).Scan(&uid)
	if err == nil {
		return uid, nil
	}
	if !errors.Is(err, pgx.ErrNoRows) {
		return "", err
	}
	var revoked bool
	err = s.pool.QueryRow(ctx,
		`SELECT user_id::text, revoked_at IS NOT NULL FROM refresh_tokens WHERE token_hash = $1`, hash).
		Scan(&uid, &revoked)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return "", store.ErrNotFound
	case err != nil:
		return "", err
	case revoked:
		return uid, store.ErrRefreshReused
	}
	return "", store.ErrNotFound // kedaluwarsa
}

func (s *Store) RevokeRefresh(ctx context.Context, hash string) error {
	_, err := s.pool.Exec(ctx,
		`UPDATE refresh_tokens SET revoked_at = now() WHERE token_hash = $1 AND revoked_at IS NULL`, hash)
	return err
}

func (s *Store) RevokeUserRefresh(ctx context.Context, userID string) error {
	_, err := s.pool.Exec(ctx,
		`UPDATE refresh_tokens SET revoked_at = now() WHERE user_id = $1 AND revoked_at IS NULL`, userID)
	return err
}

func (s *Store) Managers(ctx context.Context, tenantID string) ([]domain.User, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT id::text, tenant_id::text, COALESCE(branch_id::text,''), name, email, role, COALESCE(pin_hash,'')
		FROM users WHERE tenant_id = $1 AND active AND role IN ('owner','manager') AND pin_hash IS NOT NULL`, tenantID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []domain.User
	for rows.Next() {
		var u domain.User
		var role string
		if err := rows.Scan(&u.ID, &u.TenantID, &u.BranchID, &u.Name, &u.Email, &role, &u.PinHash); err != nil {
			return nil, err
		}
		u.Role = domain.Role(role)
		out = append(out, u)
	}
	return out, rows.Err()
}

func (s *Store) Profile(ctx context.Context, tenantID, branchID string) (domain.Profile, error) {
	p := domain.Profile{TenantID: tenantID, BranchID: branchID}
	err := s.pool.QueryRow(ctx, `
		SELECT t.name, t.tax_bps, b.name, b.address
		FROM tenants t JOIN branches b ON b.tenant_id = t.id
		WHERE t.id = $1 AND b.id = $2`, tenantID, branchID).
		Scan(&p.BusinessName, &p.TaxBps, &p.BranchName, &p.BranchAddress)
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.Profile{}, store.ErrNotFound
	}
	return p, err
}

// ---------- produk & stok ----------

func (s *Store) ListProducts(ctx context.Context, tenantID string, since int64) ([]domain.Product, int64, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT id::text, sku, name, category, price, active, rev
		FROM products WHERE tenant_id = $1 AND rev > $2 ORDER BY rev`, tenantID, since)
	if err != nil {
		return nil, since, err
	}
	defer rows.Close()
	out := []domain.Product{}
	max := since
	for rows.Next() {
		var p domain.Product
		if err := rows.Scan(&p.ID, &p.SKU, &p.Name, &p.Category, &p.Price, &p.Active, &p.Rev); err != nil {
			return nil, since, err
		}
		if p.Rev > max {
			max = p.Rev
		}
		out = append(out, p)
	}
	return out, max, rows.Err()
}

func (s *Store) CreateProduct(ctx context.Context, sc store.Scope, p domain.Product, initial int) (domain.Product, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return domain.Product{}, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	err = tx.QueryRow(ctx, `
		INSERT INTO products (tenant_id, sku, name, category, price)
		VALUES ($1,$2,$3,$4,$5) RETURNING id::text, active, rev`,
		sc.TenantID, p.SKU, p.Name, p.Category, p.Price).Scan(&p.ID, &p.Active, &p.Rev)
	if isUniqueViolation(err) {
		return domain.Product{}, store.ErrConflict
	}
	if err != nil {
		return domain.Product{}, err
	}
	if initial > 0 && sc.BranchID != "" {
		if _, err := tx.Exec(ctx, `
			INSERT INTO stock_movements (tenant_id, branch_id, product_id, delta, reason)
			VALUES ($1,$2,$3,$4,'opening')`, sc.TenantID, sc.BranchID, p.ID, initial); err != nil {
			return domain.Product{}, err
		}
	}
	return p, tx.Commit(ctx)
}

func (s *Store) UpdateProduct(ctx context.Context, tenantID, id string, pt store.ProductPatch) (domain.Product, error) {
	if !domain.IsUUID(id) {
		return domain.Product{}, store.ErrNotFound
	}
	var p domain.Product
	err := s.pool.QueryRow(ctx, `
		UPDATE products SET
		  name     = COALESCE($3, name),
		  category = COALESCE($4, category),
		  price    = COALESCE($5, price),
		  active   = COALESCE($6, active)
		WHERE tenant_id = $1 AND id = $2
		RETURNING id::text, sku, name, category, price, active, rev`,
		tenantID, id, pt.Name, pt.Category, pt.Price, pt.Active).
		Scan(&p.ID, &p.SKU, &p.Name, &p.Category, &p.Price, &p.Active, &p.Rev)
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.Product{}, store.ErrNotFound
	}
	return p, err
}

func (s *Store) StockLevels(ctx context.Context, tenantID, branchID string) (map[string]int, error) {
	out := map[string]int{}
	if branchID == "" {
		return out, nil
	}
	rows, err := s.pool.Query(ctx, `
		SELECT product_id::text, SUM(delta)::int FROM stock_movements
		WHERE tenant_id = $1 AND branch_id = $2 GROUP BY product_id`, tenantID, branchID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] = n
	}
	return out, rows.Err()
}

// ---------- operasi sinkron (idempoten) ----------

// once menjalankan fn sekali per (tenant, opID) dalam satu transaksi DB.
// Dua permintaan bersamaan dengan opID sama diserialkan oleh PRIMARY KEY sync_ops.
func (s *Store) once(ctx context.Context, tenantID, opID, typ string, fn func(tx pgx.Tx) error) (dup bool, err error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	tag, err := tx.Exec(ctx, `
		INSERT INTO sync_ops (tenant_id, op_id, type) VALUES ($1,$2,$3)
		ON CONFLICT DO NOTHING`, tenantID, opID, typ)
	if err != nil {
		return false, err
	}
	if tag.RowsAffected() == 0 {
		return true, nil
	}
	if err := fn(tx); err != nil {
		return false, err // rollback juga membatalkan baris sync_ops: aman dicoba ulang
	}
	return false, tx.Commit(ctx)
}

func (s *Store) ApplyShiftOpen(ctx context.Context, sc store.Scope, opID string, o domain.ShiftOpen) (bool, error) {
	return s.once(ctx, sc.TenantID, opID, "shift.open", func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `
			INSERT INTO shifts (id, tenant_id, branch_id, user_id, opening_cash, opened_at)
			VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT (id) DO NOTHING`,
			o.ID, sc.TenantID, sc.BranchID, sc.UserID, o.OpeningCash, o.OpenedAt)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			// ID sudah ada: harus milik tenant yang sama, kalau tidak tolak.
			var ok bool
			if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM shifts WHERE id=$1 AND tenant_id=$2)`, o.ID, sc.TenantID).Scan(&ok); err != nil {
				return err
			}
			if !ok {
				return store.ErrConflict
			}
		}
		return nil
	})
}

func (s *Store) ApplyShiftClose(ctx context.Context, sc store.Scope, opID string, c domain.ShiftClose) (bool, error) {
	return s.once(ctx, sc.TenantID, opID, "shift.close", func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `
			UPDATE shifts SET closing_cash = $3, closed_at = $4
			WHERE id = $1 AND tenant_id = $2`, c.ID, sc.TenantID, c.ClosingCash, c.ClosedAt)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return store.ErrShiftMissing
		}
		return nil
	})
}

func (s *Store) ApplySale(ctx context.Context, sc store.Scope, opID string, sale domain.Sale) (bool, error) {
	return s.once(ctx, sc.TenantID, opID, "transaction.create", func(tx pgx.Tx) error {
		var ok bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM shifts WHERE id=$1 AND tenant_id=$2)`,
			sale.ShiftID, sc.TenantID).Scan(&ok); err != nil {
			return err
		}
		if !ok {
			return store.ErrShiftMissing
		}
		tag, err := tx.Exec(ctx, `
			INSERT INTO transactions (id, tenant_id, branch_id, shift_id, user_id, number, method,
			                          discount, tax, total, paid, created_at)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12) ON CONFLICT (id) DO NOTHING`,
			sale.ID, sc.TenantID, sc.BranchID, sale.ShiftID, sc.UserID, sale.Number, string(sale.Method),
			sale.Discount, sale.Tax, sale.Total(), sale.Paid, sale.CreatedAt)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return store.ErrConflict // ID transaksi dipakai op lain
		}
		for _, l := range sale.Lines {
			// Hanya produk milik tenant ini yang boleh dijual.
			tag, err := tx.Exec(ctx, `
				INSERT INTO transaction_lines (transaction_id, product_id, qty, unit_price, line_discount)
				SELECT $1, p.id, $3, $4, $6 FROM products p WHERE p.id = $2 AND p.tenant_id = $5`,
				sale.ID, l.ProductID, l.Qty, l.UnitPrice, sc.TenantID, l.LineDiscount)
			if err != nil {
				return err
			}
			if tag.RowsAffected() == 0 {
				return store.ErrNotFound
			}
			if _, err := tx.Exec(ctx, `
				INSERT INTO stock_movements (tenant_id, branch_id, product_id, delta, reason, ref_id)
				VALUES ($1,$2,$3,$4,'sale',$5)`,
				sc.TenantID, sc.BranchID, l.ProductID, -l.Qty, sale.ID); err != nil {
				return err
			}
		}
		return nil
	})
}

// ---------- transaksi ----------

const txnCols = `t.id::text, t.shift_id::text, t.number, t.method, t.discount, t.tax, t.paid, t.created_at,
	t.branch_id::text, t.user_id::text, t.status, t.received_at,
	COALESCE((SELECT SUM(r.amount) FROM returns r WHERE r.transaction_id = t.id), 0),
	t.rev, COALESCE((SELECT u.name FROM users u WHERE u.id = t.user_id), '')`

func scanTxn(row pgx.Row) (domain.Transaction, error) {
	var t domain.Transaction
	var method, status string
	err := row.Scan(&t.ID, &t.ShiftID, &t.Number, &method, &t.Discount, &t.Tax, &t.Paid, &t.CreatedAt,
		&t.BranchID, &t.UserID, &status, &t.ReceivedAt, &t.Refunded, &t.Rev, &t.CashierName)
	t.Method, t.Status = domain.PayMethod(method), domain.TxnStatus(status)
	return t, err
}

func (s *Store) ListTransactions(ctx context.Context, sc store.Scope, limit int) ([]domain.Transaction, error) {
	if sc.BranchID == "" {
		return []domain.Transaction{}, nil
	}
	rows, err := s.pool.Query(ctx, `
		SELECT `+txnCols+` FROM transactions t
		WHERE t.tenant_id = $1 AND t.branch_id = $2
		ORDER BY t.created_at DESC LIMIT $3`, sc.TenantID, sc.BranchID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []domain.Transaction{}
	idx := map[string]int{}
	for rows.Next() {
		t, err := scanTxn(rows)
		if err != nil {
			return nil, err
		}
		idx[t.ID] = len(out)
		out = append(out, t)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	rows.Close()

	lr, err := s.pool.Query(ctx, `
		SELECT l.transaction_id::text, l.product_id::text, l.qty, l.unit_price, l.line_discount
		FROM transaction_lines l
		WHERE l.transaction_id IN (
			SELECT id FROM transactions WHERE tenant_id = $1 AND branch_id = $2
			ORDER BY created_at DESC LIMIT $3)
		ORDER BY l.id`, sc.TenantID, sc.BranchID, limit)
	if err != nil {
		return nil, err
	}
	defer lr.Close()
	for lr.Next() {
		var tid string
		var l domain.SaleLine
		if err := lr.Scan(&tid, &l.ProductID, &l.Qty, &l.UnitPrice, &l.LineDiscount); err != nil {
			return nil, err
		}
		if i, ok := idx[tid]; ok {
			out[i].Lines = append(out[i].Lines, l)
		}
	}
	return out, lr.Err()
}

// TransactionChanges: lihat store.Store. Kursor = transactions.rev.
func (s *Store) TransactionChanges(ctx context.Context, sc store.Scope, sinceRev int64, limit int) ([]domain.Transaction, int64, bool, error) {
	if sc.BranchID == "" {
		return []domain.Transaction{}, sinceRev, false, nil
	}
	rows, err := s.pool.Query(ctx, `
		SELECT `+txnCols+` FROM transactions t
		WHERE t.tenant_id = $1 AND t.branch_id = $2 AND t.rev > $3
		ORDER BY t.rev ASC LIMIT $4`, sc.TenantID, sc.BranchID, sinceRev, limit+1)
	if err != nil {
		return nil, 0, false, err
	}
	defer rows.Close()
	out := []domain.Transaction{}
	for rows.Next() {
		t, err := scanTxn(rows)
		if err != nil {
			return nil, 0, false, err
		}
		out = append(out, t)
	}
	if err := rows.Err(); err != nil {
		return nil, 0, false, err
	}
	rows.Close()
	more := len(out) > limit
	if more {
		out = out[:limit]
	}
	rev := sinceRev
	idx := make(map[string]int, len(out))
	ids := make([]string, 0, len(out))
	for i, t := range out {
		idx[t.ID] = i
		ids = append(ids, t.ID)
		if t.Rev > rev {
			rev = t.Rev
		}
	}
	if len(ids) == 0 {
		return out, rev, more, nil
	}
	lr, err := s.pool.Query(ctx, `
		SELECT l.transaction_id::text, l.product_id::text, l.qty, l.unit_price, l.line_discount, p.name
		FROM transaction_lines l JOIN products p ON p.id = l.product_id
		WHERE l.transaction_id = ANY($1::uuid[])
		ORDER BY l.id`, ids)
	if err != nil {
		return nil, 0, false, err
	}
	defer lr.Close()
	for lr.Next() {
		var tid string
		var l domain.SaleLine
		if err := lr.Scan(&tid, &l.ProductID, &l.Qty, &l.UnitPrice, &l.LineDiscount, &l.Name); err != nil {
			return nil, 0, false, err
		}
		if i, ok := idx[tid]; ok {
			out[i].Lines = append(out[i].Lines, l)
		}
	}
	if err := lr.Err(); err != nil {
		return nil, 0, false, err
	}
	lr.Close()

	// Riwayat void/retur per transaksi (waktu, nilai, barang).
	rr, err := s.pool.Query(ctx, `
		SELECT r.id::text, r.transaction_id::text, r.kind, r.amount, r.reason, r.created_at
		FROM returns r WHERE r.transaction_id = ANY($1::uuid[])
		ORDER BY r.created_at, r.id`, ids)
	if err != nil {
		return nil, 0, false, err
	}
	defer rr.Close()
	type loc struct{ txn, ret int }
	retIdx := map[string]loc{}
	for rr.Next() {
		var tid, kind string
		var ri domain.ReturnInfo
		if err := rr.Scan(&ri.ID, &tid, &kind, &ri.Amount, &ri.Reason, &ri.CreatedAt); err != nil {
			return nil, 0, false, err
		}
		ri.Kind = domain.ReturnKind(kind)
		ri.Items = []domain.ReturnItem{}
		if i, ok := idx[tid]; ok {
			out[i].Returns = append(out[i].Returns, ri)
			retIdx[ri.ID] = loc{i, len(out[i].Returns) - 1}
		}
	}
	if err := rr.Err(); err != nil {
		return nil, 0, false, err
	}
	rr.Close()
	if len(retIdx) == 0 {
		return out, rev, more, nil
	}
	retIDs := make([]string, 0, len(retIdx))
	for id := range retIdx {
		retIDs = append(retIDs, id)
	}
	ll, err := s.pool.Query(ctx, `
		SELECT return_id::text, product_id::text, qty FROM return_lines
		WHERE return_id = ANY($1::uuid[]) ORDER BY return_id, product_id`, retIDs)
	if err != nil {
		return nil, 0, false, err
	}
	defer ll.Close()
	for ll.Next() {
		var rid string
		var it domain.ReturnItem
		if err := ll.Scan(&rid, &it.ProductID, &it.Qty); err != nil {
			return nil, 0, false, err
		}
		if p, ok := retIdx[rid]; ok {
			out[p.txn].Returns[p.ret].Items = append(out[p.txn].Returns[p.ret].Items, it)
		}
	}
	return out, rev, more, ll.Err()
}

func (s *Store) GetTransaction(ctx context.Context, tenantID, id string) (domain.Transaction, error) {
	if !domain.IsUUID(id) {
		return domain.Transaction{}, store.ErrNotFound
	}
	return getTxn(ctx, s.pool, tenantID, id, false)
}

func getTxn(ctx context.Context, db q, tenantID, id string, lock bool) (domain.Transaction, error) {
	if lock {
		// Kunci dulu dalam pernyataan TERPISAH. Pada READ COMMITTED, subquery di
		// pernyataan yang sama (total retur) memakai snapshot dari sebelum menunggu
		// kunci, sehingga membaca nilai basi bila ada retur lain yang baru selesai.
		var locked string
		err := db.QueryRow(ctx, `SELECT id::text FROM transactions WHERE tenant_id = $1 AND id = $2 FOR UPDATE`,
			tenantID, id).Scan(&locked)
		if errors.Is(err, pgx.ErrNoRows) {
			return domain.Transaction{}, store.ErrNotFound
		}
		if err != nil {
			return domain.Transaction{}, err
		}
	}
	t, err := scanTxn(db.QueryRow(ctx,
		`SELECT `+txnCols+` FROM transactions t WHERE t.tenant_id = $1 AND t.id = $2`, tenantID, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return domain.Transaction{}, store.ErrNotFound
	}
	if err != nil {
		return domain.Transaction{}, err
	}
	rows, err := db.Query(ctx, `
		SELECT product_id::text, qty, unit_price, line_discount FROM transaction_lines
		WHERE transaction_id = $1 ORDER BY id`, id)
	if err != nil {
		return domain.Transaction{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var l domain.SaleLine
		if err := rows.Scan(&l.ProductID, &l.Qty, &l.UnitPrice, &l.LineDiscount); err != nil {
			return domain.Transaction{}, err
		}
		t.Lines = append(t.Lines, l)
	}
	if err := rows.Err(); err != nil {
		return domain.Transaction{}, err
	}
	rows.Close()

	rr, err := db.Query(ctx, `
		SELECT rl.product_id::text, SUM(rl.qty)::int
		FROM return_lines rl JOIN returns r ON r.id = rl.return_id
		WHERE r.transaction_id = $1 GROUP BY rl.product_id`, id)
	if err != nil {
		return domain.Transaction{}, err
	}
	defer rr.Close()
	for rr.Next() {
		var pid string
		var q int
		if err := rr.Scan(&pid, &q); err != nil {
			return domain.Transaction{}, err
		}
		if t.ReturnedQty == nil {
			t.ReturnedQty = map[string]int{}
		}
		t.ReturnedQty[pid] = q
	}
	return t, rr.Err()
}

func (s *Store) CreateReturn(ctx context.Context, sc store.Scope, txnID, retID string,
	build func(domain.Transaction) (domain.Return, error)) (domain.Return, error) {
	if !domain.IsUUID(txnID) {
		return domain.Return{}, store.ErrNotFound
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return domain.Return{}, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck

	// Kunci baris transaksi: retur serentak berurutan dan masing-masing menghitung
	// dari keadaan terbaru (nilai sudah diretur dan qty sudah diretur).
	t, err := getTxn(ctx, tx, sc.TenantID, txnID, true)
	if err != nil {
		return domain.Return{}, err
	}

	// Idempoten: id retur yang sama mengembalikan hasil sebelumnya tanpa efek baru.
	var ex domain.Return
	var exTenant, kind string
	err = tx.QueryRow(ctx, `
		SELECT id::text, tenant_id::text, transaction_id::text, kind, amount, reason,
		       requested_by::text, approved_by::text
		FROM returns WHERE id = $1`, retID).
		Scan(&ex.ID, &exTenant, &ex.TransactionID, &kind, &ex.Amount, &ex.Reason, &ex.RequestedBy, &ex.ApprovedBy)
	switch {
	case err == nil:
		if exTenant != sc.TenantID || ex.TransactionID != txnID {
			return domain.Return{}, store.ErrConflict
		}
		ex.Kind = domain.ReturnKind(kind)
		return ex, nil
	case !errors.Is(err, pgx.ErrNoRows):
		return domain.Return{}, err
	}

	r, err := build(t)
	if err != nil {
		return domain.Return{}, err
	}
	if t.Status == domain.StatusVoided || t.Refunded+r.Amount > t.Total() {
		return domain.Return{}, fmt.Errorf("%w: retur melebihi nilai transaksi atau transaksi sudah di-void", domain.ErrInvalid)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO returns (id, tenant_id, transaction_id, kind, amount, reason, requested_by, approved_by)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`,
		r.ID, sc.TenantID, r.TransactionID, string(r.Kind), r.Amount, r.Reason, r.RequestedBy, r.ApprovedBy); err != nil {
		return domain.Return{}, err
	}
	reason := "return"
	if r.Kind == domain.ReturnVoid {
		reason = "void"
	}
	for _, it := range r.Items {
		if _, err := tx.Exec(ctx, `INSERT INTO return_lines (return_id, product_id, qty) VALUES ($1,$2,$3)`,
			r.ID, it.ProductID, it.Qty); err != nil {
			return domain.Return{}, err
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO stock_movements (tenant_id, branch_id, product_id, delta, reason, ref_id)
			VALUES ($1,$2,$3,$4,$5,$6)`, sc.TenantID, t.BranchID, it.ProductID, it.Qty, reason, r.ID); err != nil {
			return domain.Return{}, err
		}
	}
	status := domain.StatusReturned
	if r.Kind == domain.ReturnVoid {
		status = domain.StatusVoided
	}
	if _, err := tx.Exec(ctx, `UPDATE transactions SET status = $2 WHERE id = $1`, r.TransactionID, string(status)); err != nil {
		return domain.Return{}, err
	}
	meta, _ := json.Marshal(map[string]any{
		"kind": r.Kind, "amount": r.Amount, "reason": r.Reason,
		"requested_by": r.RequestedBy, "approved_by": r.ApprovedBy, "at": time.Now().UTC(),
	})
	if _, err := tx.Exec(ctx, `
		INSERT INTO audit_log (tenant_id, actor_id, action, entity, entity_id, meta)
		VALUES ($1,$2,'return.approve','transaction',$3,$4::jsonb)`,
		sc.TenantID, r.ApprovedBy, r.TransactionID, string(meta)); err != nil {
		return domain.Return{}, err
	}
	if err := tx.Commit(ctx); err != nil {
		return domain.Return{}, err
	}
	return r, nil
}

func (s *Store) AdjustStock(ctx context.Context, sc store.Scope, productID string, delta int, note string) (int, error) {
	if !domain.IsUUID(productID) || sc.BranchID == "" {
		return 0, store.ErrNotFound
	}
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx) //nolint:errcheck
	// Kunci baris produk agar dua penyesuaian serentak tidak membuat saldo negatif.
	var id string
	err = tx.QueryRow(ctx, `SELECT id::text FROM products WHERE id = $1 AND tenant_id = $2 FOR UPDATE`,
		productID, sc.TenantID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, store.ErrNotFound
	}
	if err != nil {
		return 0, err
	}
	var bal int
	if err := tx.QueryRow(ctx, `
		SELECT COALESCE(SUM(delta),0)::int FROM stock_movements
		WHERE tenant_id = $1 AND branch_id = $2 AND product_id = $3`,
		sc.TenantID, sc.BranchID, productID).Scan(&bal); err != nil {
		return 0, err
	}
	if bal+delta < 0 {
		return 0, fmt.Errorf("%w: stok tidak boleh negatif (sekarang %d)", domain.ErrInvalid, bal)
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO stock_movements (tenant_id, branch_id, product_id, delta, reason, note, created_by)
		VALUES ($1,$2,$3,$4,'adjustment',$5,$6)`,
		sc.TenantID, sc.BranchID, productID, delta, note, sc.UserID); err != nil {
		return 0, err
	}
	meta, _ := json.Marshal(map[string]any{"delta": delta, "note": note, "balance": bal + delta})
	if _, err := tx.Exec(ctx, `
		INSERT INTO audit_log (tenant_id, actor_id, action, entity, entity_id, meta)
		VALUES ($1,$2,'stock.adjust','product',$3,$4::jsonb)`,
		sc.TenantID, sc.UserID, productID, string(meta)); err != nil {
		return 0, err
	}
	return bal + delta, tx.Commit(ctx)
}

func (s *Store) StockMovements(ctx context.Context, sc store.Scope, productID string, limit int) ([]domain.StockMovement, error) {
	out := []domain.StockMovement{}
	if sc.BranchID == "" || (productID != "" && !domain.IsUUID(productID)) {
		return out, nil
	}
	rows, err := s.pool.Query(ctx, `
		SELECT m.id::text, m.product_id::text, m.delta, m.reason, COALESCE(m.ref_id::text,''),
		       m.note, COALESCE(u.name,''), m.created_at
		FROM stock_movements m LEFT JOIN users u ON u.id = m.created_by
		WHERE m.tenant_id = $1 AND m.branch_id = $2 AND ($3 = '' OR m.product_id = NULLIF($3,'')::uuid)
		ORDER BY m.id DESC LIMIT $4`, sc.TenantID, sc.BranchID, productID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var m domain.StockMovement
		if err := rows.Scan(&m.ID, &m.ProductID, &m.Delta, &m.Reason, &m.RefID, &m.Note, &m.By, &m.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *Store) AuditLog(ctx context.Context, tenantID string, limit int) ([]domain.AuditEntry, error) {
	rows, err := s.pool.Query(ctx, `
		SELECT a.id::text, COALESCE(u.name,''), a.action, a.entity, a.entity_id, a.meta, a.created_at
		FROM audit_log a LEFT JOIN users u ON u.id = a.actor_id
		WHERE a.tenant_id = $1 ORDER BY a.id DESC LIMIT $2`, tenantID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []domain.AuditEntry{}
	for rows.Next() {
		var e domain.AuditEntry
		var meta []byte
		if err := rows.Scan(&e.ID, &e.Actor, &e.Action, &e.Entity, &e.EntityID, &meta, &e.CreatedAt); err != nil {
			return nil, err
		}
		if err := json.Unmarshal(meta, &e.Meta); err != nil || e.Meta == nil {
			e.Meta = map[string]any{}
		}
		out = append(out, e)
	}
	return out, rows.Err()
}
