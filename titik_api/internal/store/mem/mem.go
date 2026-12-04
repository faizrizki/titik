// Package mem: implementasi Store in-memory untuk pengembangan lokal dan test.
package mem

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

type shift struct {
	domain.ShiftOpen
	TenantID, BranchID, UserID string
	ClosingCash                *int64
}

type Store struct {
	mu       sync.Mutex
	rev      int64
	txnRev   int64
	users    []domain.User
	products map[string]*prod // id -> produk
	stock    map[string]int   // tenant|branch|product -> qty
	shifts   map[string]*shift
	txns     map[string]*domain.Transaction
	order    []string
	ops      map[string]bool // tenant|op
	Audit    []string
	profiles map[string]domain.Profile // tenant|branch
	refresh  map[string]*refreshTok
	returns  map[string]domain.Return  // id retur -> hasil
	retAt    map[string]time.Time      // id retur -> waktu
	retOrder map[string][]string       // txn -> id retur berurutan
	returned map[string]map[string]int // txn -> produk -> qty teretur
	moves    []move                    // riwayat stok, urut waktu
	auditLog []domain.AuditEntry       // sejajar dengan auditTen (tenant pemilik)
	auditTen []string
}

type move struct {
	tenant, branch, by string
	domain.StockMovement
}

// addAudit mencatat entri audit terstruktur. Pemanggil memegang s.mu.
func (s *Store) addAudit(tenant, actorID, action, entity, entityID string, meta map[string]any) {
	name := ""
	for _, u := range s.users {
		if u.ID == actorID {
			name = u.Name
		}
	}
	s.auditLog = append(s.auditLog, domain.AuditEntry{
		ID: strconv.Itoa(len(s.auditLog) + 1), Actor: name, Action: action, Entity: entity,
		EntityID: entityID, Meta: meta, CreatedAt: time.Now().UTC(),
	})
	s.auditTen = append(s.auditTen, tenant)
}

// addMove mencatat riwayat stok. Pemanggil memegang s.mu.
func (s *Store) addMove(tenant, branch, by, pid string, delta int, reason, ref, note string) {
	s.moves = append(s.moves, move{tenant: tenant, branch: branch, by: by, StockMovement: domain.StockMovement{
		ID: strconv.Itoa(len(s.moves) + 1), ProductID: pid, Delta: delta, Reason: reason,
		RefID: ref, Note: note, CreatedAt: time.Now().UTC(),
	}})
}

type refreshTok struct {
	userID  string
	expires time.Time
	revoked bool
}

type prod struct {
	domain.Product
	TenantID string
}

func New() *Store {
	return &Store{
		products: map[string]*prod{}, stock: map[string]int{},
		shifts: map[string]*shift{}, txns: map[string]*domain.Transaction{},
		ops: map[string]bool{}, profiles: map[string]domain.Profile{}, refresh: map[string]*refreshTok{},
		returns: map[string]domain.Return{}, returned: map[string]map[string]int{},
		retAt: map[string]time.Time{}, retOrder: map[string][]string{},
	}
}

func key(parts ...string) string { return strings.Join(parts, "|") }

func (s *Store) Ping(context.Context) error { return nil }

func (s *Store) SetProfile(p domain.Profile) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.profiles[key(p.TenantID, p.BranchID)] = p
}

func (s *Store) Profile(_ context.Context, tenantID, branchID string) (domain.Profile, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if p, ok := s.profiles[key(tenantID, branchID)]; ok {
		return p, nil
	}
	return domain.Profile{}, store.ErrNotFound
}

func (s *Store) AddUser(u domain.User) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.users = append(s.users, u)
}

func (s *Store) UserByEmail(_ context.Context, email string) (domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, u := range s.users {
		if strings.EqualFold(u.Email, email) && !u.Disabled {
			return u, nil
		}
	}
	return domain.User{}, store.ErrNotFound
}

func (s *Store) UserByID(_ context.Context, id string) (domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, u := range s.users {
		if u.ID == id && !u.Disabled {
			return u, nil
		}
	}
	return domain.User{}, store.ErrNotFound
}

// ListUsers: semua akun tenant (termasuk nonaktif), urut nama.
func (s *Store) ListUsers(_ context.Context, tenantID string) ([]domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []domain.User{}
	for _, u := range s.users {
		if u.TenantID == tenantID {
			out = append(out, u)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		a, b := strings.ToLower(out[i].Name), strings.ToLower(out[j].Name)
		if a != b {
			return a < b
		}
		return out[i].ID < out[j].ID
	})
	return out, nil
}

func (s *Store) CreateUser(_ context.Context, actorID string, u domain.User) (domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, x := range s.users {
		if strings.EqualFold(x.Email, u.Email) {
			return domain.User{}, store.ErrConflict
		}
	}
	if u.ID == "" {
		u.ID = domain.NewUUID()
	}
	s.users = append(s.users, u)
	s.addAudit(u.TenantID, actorID, "user.create", "user", u.ID, map[string]any{
		"name": u.Name, "email": u.Email, "role": string(u.Role),
	})
	return u, nil
}

func (s *Store) UpdateUser(_ context.Context, tenantID, actorID, id string, p store.UserPatch) (domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	idx, owners := -1, 0
	for i, u := range s.users {
		if u.TenantID != tenantID {
			continue
		}
		if u.ID == id {
			idx = i
		} else if u.Role == domain.RoleOwner && !u.Disabled {
			owners++
		}
	}
	if idx < 0 {
		return domain.User{}, store.ErrNotFound
	}
	nu, events, err := store.ApplyUserPatch(actorID, s.users[idx], p, owners)
	if err != nil {
		return domain.User{}, err
	}
	s.users[idx] = nu
	for _, e := range events {
		s.addAudit(tenantID, actorID, e.Action, "user", id, e.Meta)
	}
	return nu, nil
}

func (s *Store) ChangePassword(_ context.Context, userID, hash string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.users {
		if s.users[i].ID == userID {
			s.users[i].PasswordHash = hash
			s.users[i].MustChangePassword = false
			return nil
		}
	}
	return store.ErrNotFound
}

func (s *Store) SaveRefresh(_ context.Context, userID, hash string, expires time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.refresh[hash] = &refreshTok{userID: userID, expires: expires}
	return nil
}

func (s *Store) UseRefresh(_ context.Context, hash string, now time.Time) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.refresh[hash]
	switch {
	case !ok:
		return "", store.ErrNotFound
	case t.revoked:
		return t.userID, store.ErrRefreshReused
	case !now.Before(t.expires):
		return "", store.ErrNotFound
	}
	t.revoked = true
	return t.userID, nil
}

func (s *Store) RevokeRefresh(_ context.Context, hash string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t, ok := s.refresh[hash]; ok {
		t.revoked = true
	}
	return nil
}

func (s *Store) RevokeUserRefresh(_ context.Context, userID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, t := range s.refresh {
		if t.userID == userID {
			t.revoked = true
		}
	}
	return nil
}

func (s *Store) Managers(_ context.Context, tenantID string) ([]domain.User, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []domain.User
	for _, u := range s.users {
		if u.TenantID == tenantID && u.Role.CanApprove() && !u.Disabled {
			out = append(out, u)
		}
	}
	return out, nil
}

func (s *Store) ListProducts(_ context.Context, tenantID string, since int64) ([]domain.Product, int64, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []domain.Product{}
	max := since
	for _, p := range s.products {
		if p.TenantID == tenantID && p.Rev > since {
			out = append(out, p.Product)
			if p.Rev > max {
				max = p.Rev
			}
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Rev < out[j].Rev })
	return out, max, nil
}

func (s *Store) CreateProduct(_ context.Context, sc store.Scope, p domain.Product, initial int) (domain.Product, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, e := range s.products {
		if e.TenantID == sc.TenantID && strings.EqualFold(e.SKU, p.SKU) {
			return domain.Product{}, store.ErrConflict
		}
	}
	s.rev++
	p.ID, p.Rev, p.Active = domain.NewUUID(), s.rev, true
	s.products[p.ID] = &prod{Product: p, TenantID: sc.TenantID}
	if initial != 0 {
		s.stock[key(sc.TenantID, sc.BranchID, p.ID)] += initial
		s.addMove(sc.TenantID, sc.BranchID, sc.UserID, p.ID, initial, "opening", "", "")
	}
	return p, nil
}

func (s *Store) UpdateProduct(_ context.Context, tenantID, id string, pt store.ProductPatch) (domain.Product, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.products[id]
	if !ok || p.TenantID != tenantID {
		return domain.Product{}, store.ErrNotFound
	}
	if pt.Name != nil {
		p.Name = *pt.Name
	}
	if pt.Category != nil {
		p.Category = *pt.Category
	}
	if pt.Price != nil {
		p.Price = *pt.Price
	}
	if pt.Active != nil {
		p.Active = *pt.Active
	}
	s.rev++
	p.Rev = s.rev
	return p.Product, nil
}

func (s *Store) StockLevels(_ context.Context, tenantID, branchID string) (map[string]int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]int{}
	prefix := key(tenantID, branchID) + "|"
	for k, v := range s.stock {
		if strings.HasPrefix(k, prefix) {
			out[strings.TrimPrefix(k, prefix)] = v
		}
	}
	return out, nil
}

func (s *Store) seen(tenant, op string) bool {
	k := key(tenant, op)
	if s.ops[k] {
		return true
	}
	s.ops[k] = true
	return false
}

func (s *Store) ApplyShiftOpen(_ context.Context, sc store.Scope, opID string, o domain.ShiftOpen) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.seen(sc.TenantID, opID) {
		return true, nil
	}
	s.shifts[o.ID] = &shift{ShiftOpen: o, TenantID: sc.TenantID, BranchID: sc.BranchID, UserID: sc.UserID}
	return false, nil
}

func (s *Store) ApplyShiftClose(_ context.Context, sc store.Scope, opID string, c domain.ShiftClose) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sh, ok := s.shifts[c.ID]
	if !ok || sh.TenantID != sc.TenantID {
		return false, store.ErrShiftMissing
	}
	if s.seen(sc.TenantID, opID) {
		return true, nil
	}
	sh.ClosingCash = &c.ClosingCash
	return false, nil
}

func (s *Store) ApplySale(_ context.Context, sc store.Scope, opID string, sale domain.Sale) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sh, ok := s.shifts[sale.ShiftID]
	if !ok || sh.TenantID != sc.TenantID {
		return false, store.ErrShiftMissing
	}
	for _, l := range sale.Lines {
		if p, ok := s.products[l.ProductID]; !ok || p.TenantID != sc.TenantID {
			return false, store.ErrNotFound
		}
	}
	if s.seen(sc.TenantID, opID) {
		return true, nil
	}
	s.txns[sale.ID] = &domain.Transaction{
		Sale: sale, BranchID: sc.BranchID, UserID: sc.UserID,
		Status: domain.StatusPaid, ReceivedAt: time.Now(),
	}
	s.txnRev++
	s.txns[sale.ID].Rev = s.txnRev
	s.order = append(s.order, sale.ID)
	for _, l := range sale.Lines {
		s.stock[key(sc.TenantID, sc.BranchID, l.ProductID)] -= l.Qty
		s.addMove(sc.TenantID, sc.BranchID, sc.UserID, l.ProductID, -l.Qty, "sale", sale.ID, "")
	}
	return false, nil
}

func (s *Store) ListTransactions(_ context.Context, sc store.Scope, limit int) ([]domain.Transaction, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []domain.Transaction{}
	for i := len(s.order) - 1; i >= 0 && len(out) < limit; i-- {
		t := s.txns[s.order[i]]
		if t.BranchID == sc.BranchID {
			out = append(out, *t)
		}
	}
	return out, nil
}

// TransactionChanges: lihat store.Store. Nama produk dan kasir diisi saat dibaca.
func (s *Store) TransactionChanges(_ context.Context, sc store.Scope, sinceRev int64, limit int) ([]domain.Transaction, int64, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var all []domain.Transaction
	for _, id := range s.order {
		t := s.txns[id]
		if t.BranchID != sc.BranchID || t.Rev <= sinceRev {
			continue
		}
		if sh, ok := s.shifts[t.ShiftID]; !ok || sh.TenantID != sc.TenantID {
			continue
		}
		out := *t
		out.Lines = append([]domain.SaleLine(nil), t.Lines...)
		for i, l := range out.Lines {
			if p, ok := s.products[l.ProductID]; ok {
				out.Lines[i].Name = p.Name
			}
		}
		for _, u := range s.users {
			if u.ID == t.UserID {
				out.CashierName = u.Name
				break
			}
		}
		for _, rid := range s.retOrder[t.ID] {
			r := s.returns[rid]
			out.Returns = append(out.Returns, domain.ReturnInfo{ID: r.ID, Kind: r.Kind, Amount: r.Amount,
				Reason: r.Reason, CreatedAt: s.retAt[rid], Items: append([]domain.ReturnItem(nil), r.Items...)})
		}
		all = append(all, out)
	}
	sort.Slice(all, func(i, j int) bool { return all[i].Rev < all[j].Rev })
	more := len(all) > limit
	if more {
		all = all[:limit]
	}
	rev := sinceRev
	if n := len(all); n > 0 {
		rev = all[n-1].Rev
	}
	if all == nil {
		all = []domain.Transaction{}
	}
	return all, rev, more, nil
}

func (s *Store) GetTransaction(_ context.Context, tenantID, id string) (domain.Transaction, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.txnLocked(tenantID, id)
}

// txnLocked: salinan transaksi beserta qty yang sudah diretur. Wajib memegang s.mu.
func (s *Store) txnLocked(tenantID, id string) (domain.Transaction, error) {
	t, ok := s.txns[id]
	if !ok {
		return domain.Transaction{}, store.ErrNotFound
	}
	if sh, ok := s.shifts[t.ShiftID]; !ok || sh.TenantID != tenantID {
		return domain.Transaction{}, store.ErrNotFound
	}
	out := *t
	if rq := s.returned[id]; len(rq) > 0 {
		out.ReturnedQty = map[string]int{}
		for k, v := range rq {
			out.ReturnedQty[k] = v
		}
	}
	return out, nil
}

func (s *Store) CreateReturn(_ context.Context, sc store.Scope, txnID, retID string,
	build func(domain.Transaction) (domain.Return, error)) (domain.Return, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	snap, err := s.txnLocked(sc.TenantID, txnID)
	if err != nil {
		return domain.Return{}, err
	}
	if ex, ok := s.returns[retID]; ok {
		if ex.TransactionID != txnID {
			return domain.Return{}, store.ErrConflict
		}
		return ex, nil // sudah diproses
	}
	r, err := build(snap)
	if err != nil {
		return domain.Return{}, err
	}
	if snap.Status == domain.StatusVoided || snap.Refunded+r.Amount > snap.Total() {
		return domain.Return{}, errors.Join(domain.ErrInvalid, errors.New("retur melebihi nilai transaksi atau transaksi sudah di-void"))
	}
	t := s.txns[txnID]
	if r.Kind == domain.ReturnVoid {
		t.Status = domain.StatusVoided
	} else {
		t.Status = domain.StatusReturned
	}
	t.Refunded += r.Amount
	s.txnRev++
	t.Rev = s.txnRev
	if s.returned[txnID] == nil {
		s.returned[txnID] = map[string]int{}
	}
	for _, it := range r.Items {
		s.stock[key(sc.TenantID, t.BranchID, it.ProductID)] += it.Qty
		reason := "return"
		if r.Kind == domain.ReturnVoid {
			reason = "void"
		}
		s.addMove(sc.TenantID, t.BranchID, sc.UserID, it.ProductID, it.Qty, reason, r.ID, "")
		s.returned[txnID][it.ProductID] += it.Qty
	}
	s.returns[r.ID] = r
	s.retAt[r.ID] = time.Now()
	s.retOrder[txnID] = append(s.retOrder[txnID], r.ID)
	s.Audit = append(s.Audit, "return:"+r.ID+":approved_by:"+r.ApprovedBy)
	s.addAudit(sc.TenantID, r.ApprovedBy, "return.approve", "transaction", txnID, map[string]any{
		"kind": r.Kind, "amount": r.Amount, "reason": r.Reason,
		"requested_by": r.RequestedBy, "approved_by": r.ApprovedBy,
	})
	return r, nil
}

// Seed mengisi data demo (sama dengan prototipe). Idempoten.
func (s *Store) Seed() (tenantID, branchID string, err error) {
	tenantID, branchID = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"
	if _, e := s.UserByEmail(context.Background(), "sari@kopisudut.id"); e == nil {
		return tenantID, branchID, nil
	}
	s.SetProfile(domain.Profile{TenantID: tenantID, BusinessName: "Kopi Sudut", BranchID: branchID,
		BranchName: "Sudut Dipatiukur", BranchAddress: "Jl. Dipati Ukur"})
	pw, _ := auth.Hash("rahasia123")
	pin, _ := auth.Hash("1234")
	s.AddUser(domain.User{ID: domain.NewUUID(), TenantID: tenantID, BranchID: branchID, Name: "Sari Lestari", Email: "sari@kopisudut.id", Role: domain.RoleCashier, PasswordHash: pw})
	s.AddUser(domain.User{ID: domain.NewUUID(), TenantID: tenantID, BranchID: branchID, Name: "Dimas Prakoso", Email: "dimas@kopisudut.id", Role: domain.RoleManager, PasswordHash: pw, PinHash: pin})
	s.AddUser(domain.User{ID: domain.NewUUID(), TenantID: tenantID, BranchID: branchID, Name: "Rina Owner", Email: "owner@kopisudut.id", Role: domain.RoleOwner, PasswordHash: pw, PinHash: pin})
	sc := store.Scope{TenantID: tenantID, BranchID: branchID}
	for _, p := range []struct {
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
	} {
		if _, err := s.CreateProduct(context.Background(), sc, domain.Product{SKU: p.sku, Name: p.name, Category: p.cat, Price: p.price}, p.stock); err != nil {
			return "", "", err
		}
	}
	return tenantID, branchID, nil
}

func (s *Store) AdjustStock(_ context.Context, sc store.Scope, productID string, delta int, note string) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.products[productID]
	if !ok || p.TenantID != sc.TenantID {
		return 0, store.ErrNotFound
	}
	k := key(sc.TenantID, sc.BranchID, productID)
	if s.stock[k]+delta < 0 {
		return 0, fmt.Errorf("%w: stok tidak boleh negatif (sekarang %d)", domain.ErrInvalid, s.stock[k])
	}
	s.stock[k] += delta
	s.addMove(sc.TenantID, sc.BranchID, sc.UserID, productID, delta, "adjustment", "", note)
	s.Audit = append(s.Audit, "stock.adjust")
	s.addAudit(sc.TenantID, sc.UserID, "stock.adjust", "product", productID, map[string]any{
		"delta": delta, "note": note, "balance": s.stock[k],
	})
	return s.stock[k], nil
}

func (s *Store) StockMovements(_ context.Context, sc store.Scope, productID string, limit int) ([]domain.StockMovement, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []domain.StockMovement{}
	for i := len(s.moves) - 1; i >= 0 && len(out) < limit; i-- {
		m := s.moves[i]
		if m.tenant != sc.TenantID || m.branch != sc.BranchID || (productID != "" && m.ProductID != productID) {
			continue
		}
		sm := m.StockMovement
		for _, u := range s.users {
			if u.ID == m.by && m.Reason == "adjustment" {
				sm.By = u.Name
			}
		}
		out = append(out, sm)
	}
	return out, nil
}

func (s *Store) AuditLog(_ context.Context, tenantID string, limit int) ([]domain.AuditEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := []domain.AuditEntry{}
	for i := len(s.auditLog) - 1; i >= 0 && len(out) < limit; i-- {
		if s.auditTen[i] == tenantID {
			out = append(out, s.auditLog[i])
		}
	}
	return out, nil
}
