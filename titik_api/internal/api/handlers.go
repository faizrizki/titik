package api

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"strconv"
	"strings"

	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

func (s *Server) health(w http.ResponseWriter, r *http.Request) {
	if err := s.Store.Ping(r.Context()); err != nil {
		writeErr(w, 503, "unavailable", "database tidak tersedia")
		return
	}
	writeJSON(w, 200, map[string]string{"status": "ok"})
}

// ---------- auth ----------

type loginReq struct {
	Email    string `json:"email"`
	Password string `json:"password"`
}

type userView struct {
	ID       string      `json:"id"`
	Name     string      `json:"name"`
	Email    string      `json:"email"`
	Role     domain.Role `json:"role"`
	TenantID string      `json:"tenant_id"`
	BranchID string      `json:"branch_id"`
	// MustChangePassword: kata sandi masih sementara; klien meminta penggantian.
	MustChangePassword bool `json:"must_change_password"`
}

func viewOf(u domain.User) userView {
	return userView{u.ID, u.Name, u.Email, u.Role, u.TenantID, u.BranchID, u.MustChangePassword}
}

func (s *Server) login(w http.ResponseWriter, r *http.Request) {
	var in loginReq
	if !decode(w, r, &in) {
		return
	}
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	key := strings.ToLower(in.Email) + "|" + host
	if !s.limiter.allow(key, s.Now()) {
		writeErr(w, 429, "too_many_attempts", "terlalu banyak percobaan, coba lagi sebentar")
		return
	}
	u, err := s.Store.UserByEmail(r.Context(), strings.TrimSpace(in.Email))
	// Selalu jalankan verifikasi agar waktu respons tidak membocorkan keberadaan email.
	hash := u.PasswordHash
	if err != nil {
		hash = s.dummy
	}
	if !auth.Verify(in.Password, hash) || err != nil {
		writeErr(w, 401, "invalid_credentials", "email atau kata sandi salah")
		return
	}
	s.issueSession(w, r, u)
}

func tokenHash(tok string) string {
	h := sha256.Sum256([]byte(tok))
	return hex.EncodeToString(h[:])
}

// issueSession membuat access token (JWT) + refresh token opak baru dan menjawab.
func (s *Server) issueSession(w http.ResponseWriter, r *http.Request, u domain.User) {
	tok, err := auth.Issue(s.Secret, auth.Claims{Sub: u.ID, Tenant: u.TenantID, Branch: u.BranchID, Role: string(u.Role)}, s.TokenTTL, s.Now())
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		s.storeErr(w, r, err)
		return
	}
	refresh := base64.RawURLEncoding.EncodeToString(raw)
	if err := s.Store.SaveRefresh(r.Context(), u.ID, tokenHash(refresh), s.Now().Add(s.RefreshTTL)); err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{
		"access_token": tok, "refresh_token": refresh, "token_type": "Bearer",
		"expires_in": int(s.TokenTTL.Seconds()), "user": viewOf(u),
	})
}

type refreshReq struct {
	RefreshToken string `json:"refresh_token"`
}

// refresh menukar refresh token dengan pasangan token baru (rotasi). Pemakaian
// ulang token yang sudah dicabut mencabut semua sesi pengguna itu.
func (s *Server) refresh(w http.ResponseWriter, r *http.Request) {
	var in refreshReq
	if !decode(w, r, &in) {
		return
	}
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	if !s.limiter.allow("refresh|"+host, s.Now()) {
		writeErr(w, 429, "too_many_attempts", "terlalu banyak percobaan, coba lagi sebentar")
		return
	}
	uid, err := s.Store.UseRefresh(r.Context(), tokenHash(in.RefreshToken), s.Now())
	switch {
	case errors.Is(err, store.ErrRefreshReused):
		_ = s.Store.RevokeUserRefresh(r.Context(), uid)
		s.Log.Warn("refresh token dipakai ulang; semua sesi dicabut", "user", uid)
		writeErr(w, 401, "refresh_reused", "sesi tidak valid, masuk kembali")
		return
	case errors.Is(err, store.ErrNotFound):
		writeErr(w, 401, "invalid_refresh", "sesi berakhir, masuk kembali")
		return
	case err != nil:
		s.storeErr(w, r, err)
		return
	}
	u, err := s.Store.UserByID(r.Context(), uid)
	if err != nil {
		writeErr(w, 401, "invalid_refresh", "sesi berakhir, masuk kembali")
		return
	}
	s.issueSession(w, r, u)
}

func (s *Server) logout(w http.ResponseWriter, r *http.Request) {
	var in refreshReq
	if !decode(w, r, &in) {
		return
	}
	_ = s.Store.RevokeRefresh(r.Context(), tokenHash(in.RefreshToken))
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) me(w http.ResponseWriter, _ *http.Request, c auth.Claims) {
	writeJSON(w, 200, map[string]string{"id": c.Sub, "tenant_id": c.Tenant, "branch_id": c.Branch, "role": c.Role})
}

func (s *Server) profile(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	p, err := s.Store.Profile(r.Context(), c.Tenant, c.Branch)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, p)
}

// ---------- produk & stok ----------

func revParam(r *http.Request) int64 {
	v, _ := strconv.ParseInt(r.URL.Query().Get("since_rev"), 10, 64)
	return v
}

func (s *Server) listProducts(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	items, rev, err := s.Store.ListProducts(r.Context(), c.Tenant, revParam(r))
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"items": items, "rev": rev})
}

type createProductReq struct {
	SKU          string `json:"sku"`
	Name         string `json:"name"`
	Category     string `json:"category"`
	Price        int64  `json:"price"`
	InitialStock int    `json:"initial_stock"`
}

func (s *Server) createProduct(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanManageCatalog() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh mengubah katalog")
		return
	}
	var in createProductReq
	if !decode(w, r, &in) {
		return
	}
	in.SKU, in.Name = strings.TrimSpace(in.SKU), strings.TrimSpace(in.Name)
	if in.SKU == "" || in.Name == "" || in.Price < 0 || in.InitialStock < 0 {
		writeErr(w, 422, "invalid", "sku, nama wajib; harga dan stok awal tidak boleh negatif")
		return
	}
	p, err := s.Store.CreateProduct(r.Context(), scopeOf(c),
		domain.Product{SKU: in.SKU, Name: in.Name, Category: in.Category, Price: in.Price}, in.InitialStock)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 201, p)
}

type patchProductReq struct {
	Name     *string `json:"name"`
	Category *string `json:"category"`
	Price    *int64  `json:"price"`
	Active   *bool   `json:"active"`
}

func (s *Server) updateProduct(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanManageCatalog() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh mengubah katalog")
		return
	}
	var in patchProductReq
	if !decode(w, r, &in) {
		return
	}
	if in.Price != nil && *in.Price < 0 {
		writeErr(w, 422, "invalid", "harga tidak boleh negatif")
		return
	}
	p, err := s.Store.UpdateProduct(r.Context(), c.Tenant, r.PathValue("id"),
		store.ProductPatch{Name: in.Name, Category: in.Category, Price: in.Price, Active: in.Active})
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, p)
}

func (s *Server) stock(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	lv, err := s.Store.StockLevels(r.Context(), c.Tenant, c.Branch)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"branch_id": c.Branch, "levels": lv})
}

type adjustStockReq struct {
	ProductID string `json:"product_id"`
	Delta     int    `json:"delta"`
	Note      string `json:"note"`
}

// adjustStock: penyesuaian stok manual (koreksi hitung, rusak, hilang, dst).
func (s *Server) adjustStock(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanManageCatalog() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh menyesuaikan stok")
		return
	}
	var in adjustStockReq
	if !decode(w, r, &in) {
		return
	}
	in.Note = strings.TrimSpace(in.Note)
	if in.Delta == 0 || in.Delta > 1_000_000 || in.Delta < -1_000_000 {
		writeErr(w, 422, "invalid", "jumlah penyesuaian tidak boleh nol dan masuk akal")
		return
	}
	if in.Note == "" || len(in.Note) > 200 {
		writeErr(w, 422, "invalid", "alasan wajib diisi (maksimal 200 karakter)")
		return
	}
	bal, err := s.Store.AdjustStock(r.Context(), scopeOf(c), in.ProductID, in.Delta, in.Note)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"product_id": in.ProductID, "balance": bal})
}

// stockMovements: riwayat stok cabang, terbaru dulu.
func (s *Server) stockMovements(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanManageCatalog() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh melihat riwayat stok")
		return
	}
	limit := 100
	if v := r.URL.Query().Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 500 {
			writeErr(w, 422, "invalid", "limit harus 1..500")
			return
		}
		limit = n
	}
	items, err := s.Store.StockMovements(r.Context(), scopeOf(c), r.URL.Query().Get("product_id"), limit)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"items": items})
}

// auditLog: catatan audit tenant (retur disetujui, stok disesuaikan), terbaru dulu.
func (s *Server) auditLog(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanApprove() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh membaca audit log")
		return
	}
	limit := 100
	if v := r.URL.Query().Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 500 {
			writeErr(w, 422, "invalid", "limit harus 1..500")
			return
		}
		limit = n
	}
	items, err := s.Store.AuditLog(r.Context(), c.Tenant, limit)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{"items": items})
}

// ---------- sinkronisasi ----------

type syncOp struct {
	OpID    string          `json:"op_id"`
	Type    string          `json:"type"`
	Payload json.RawMessage `json:"payload"`
}

type syncResult struct {
	OpID      string `json:"op_id"`
	Status    string `json:"status"` // applied | duplicate | rejected | error
	Code      string `json:"code,omitempty"`
	Message   string `json:"message,omitempty"`
	Retryable bool   `json:"retryable"`
}

const maxOps = 200

func (s *Server) syncPush(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	var in struct {
		Ops []syncOp `json:"ops"`
	}
	if !decode(w, r, &in) {
		return
	}
	if len(in.Ops) > maxOps {
		writeErr(w, 413, "too_many_ops", "maksimal "+strconv.Itoa(maxOps)+" operasi per permintaan")
		return
	}
	sc := scopeOf(c)
	out := make([]syncResult, 0, len(in.Ops))
	for _, op := range in.Ops {
		out = append(out, s.applyOp(r, sc, op))
	}
	writeJSON(w, 200, map[string]any{"results": out})
}

func (s *Server) applyOp(r *http.Request, sc store.Scope, op syncOp) syncResult {
	res := syncResult{OpID: op.OpID}
	if !domain.IsUUID(op.OpID) {
		return syncResult{OpID: op.OpID, Status: "rejected", Code: "invalid", Message: "op_id harus UUID"}
	}
	var dup bool
	var err error
	ctx := r.Context()

	strict := func(dst any) error {
		dec := json.NewDecoder(strings.NewReader(string(op.Payload)))
		dec.DisallowUnknownFields()
		if e := dec.Decode(dst); e != nil {
			return errors.Join(domain.ErrInvalid, e)
		}
		return nil
	}

	switch op.Type {
	case "shift.open":
		var p domain.ShiftOpen
		if err = strict(&p); err == nil {
			if err = p.Validate(); err == nil {
				dup, err = s.Store.ApplyShiftOpen(ctx, sc, op.OpID, p)
			}
		}
	case "shift.close":
		var p domain.ShiftClose
		if err = strict(&p); err == nil {
			if err = p.Validate(); err == nil {
				dup, err = s.Store.ApplyShiftClose(ctx, sc, op.OpID, p)
			}
		}
	case "transaction.create":
		var p domain.Sale
		if err = strict(&p); err == nil {
			if err = p.Validate(); err == nil {
				err = s.checkTax(ctx, sc, p)
			}
			if err == nil {
				dup, err = s.Store.ApplySale(ctx, sc, op.OpID, p)
			}
		}
	default:
		err = errors.Join(domain.ErrInvalid, errors.New("tipe operasi tidak dikenal: "+op.Type))
	}

	switch {
	case err == nil && dup:
		res.Status = "duplicate"
	case err == nil:
		res.Status = "applied"
	case errors.Is(err, store.ErrShiftMissing):
		// Urutan operasi salah atau shift belum terkirim: klien boleh mencoba lagi.
		res.Status, res.Code, res.Message, res.Retryable = "rejected", "shift_missing", err.Error(), true
	case errors.Is(err, store.ErrNotFound):
		res.Status, res.Code, res.Message = "rejected", "unknown_reference", "produk atau data rujukan tidak dikenal server"
	case errors.Is(err, domain.ErrInvalid):
		res.Status, res.Code, res.Message = "rejected", "invalid", err.Error()
	default:
		s.Log.Error("sync op", "err", err, "type", op.Type, "op", op.OpID)
		res.Status, res.Code, res.Message, res.Retryable = "error", "internal", "gagal diproses, coba lagi", true
	}
	return res
}

func (s *Server) syncPull(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	prods, rev, err := s.Store.ListProducts(r.Context(), c.Tenant, revParam(r))
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	lv, err := s.Store.StockLevels(r.Context(), c.Tenant, c.Branch)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 200, map[string]any{
		"products": prods, "stock": lv, "rev": rev, "server_time": s.Now().UTC(),
	})
}

// ---------- transaksi & retur ----------

// checkTax membandingkan pajak penjualan dengan tarif tenant saat ini.
func (s *Server) checkTax(ctx context.Context, sc store.Scope, p domain.Sale) error {
	prof, err := s.Store.Profile(ctx, sc.TenantID, sc.BranchID)
	if err != nil {
		return err
	}
	return p.ValidateTax(prof.TaxBps)
}

func (s *Server) listTransactions(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	// Mode delta (?since_rev=): untuk dasbor/web admin di perangkat lain. Memuat
	// penjualan semua kasir, jadi hanya owner/manajer.
	if r.URL.Query().Has("since_rev") {
		if c.Role != string(domain.RoleOwner) && c.Role != string(domain.RoleManager) {
			writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh membaca penjualan semua kasir")
			return
		}
		items, rev, more, err := s.Store.TransactionChanges(r.Context(), scopeOf(c), revParam(r), limit)
		if err != nil {
			s.storeErr(w, r, err)
			return
		}
		writeJSON(w, 200, map[string]any{"items": items, "rev": rev, "has_more": more})
		return
	}
	items, err := s.Store.ListTransactions(r.Context(), scopeOf(c), limit)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	if !domain.Role(c.Role).CanApprove() { // kasir hanya melihat transaksinya sendiri
		own := items[:0]
		for _, t := range items {
			if t.UserID == c.Sub {
				own = append(own, t)
			}
		}
		items = own
	}
	writeJSON(w, 200, map[string]any{"items": items})
}

func (s *Server) getTransaction(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	t, err := s.Store.GetTransaction(r.Context(), c.Tenant, r.PathValue("id"))
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	if !domain.Role(c.Role).CanApprove() && t.UserID != c.Sub {
		writeErr(w, 404, "not_found", "data tidak ditemukan") // kasir: hanya miliknya
		return
	}
	writeJSON(w, 200, t)
}

type returnReq struct {
	ID         string              `json:"id"`
	Kind       domain.ReturnKind   `json:"kind"`
	Items      []domain.ReturnItem `json:"items"`
	Reason     string              `json:"reason"`
	ManagerPIN string              `json:"manager_pin"`
}

func (s *Server) createReturn(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	var in returnReq
	if !decode(w, r, &in) {
		return
	}
	if strings.TrimSpace(in.Reason) == "" {
		writeErr(w, 422, "invalid", "alasan wajib diisi")
		return
	}
	if in.ID == "" {
		in.ID = domain.NewUUID()
	} else if !domain.IsUUID(in.ID) {
		writeErr(w, 422, "invalid", "id harus UUID")
		return
	}
	if !s.limiter.allow("pin|"+c.Sub, s.Now()) {
		writeErr(w, 429, "too_many_attempts", "terlalu banyak percobaan PIN")
		return
	}

	approver, ok := s.findApprover(r, c, in.ManagerPIN)
	if !ok {
		writeErr(w, 403, "bad_pin", "PIN manajer salah")
		return
	}
	// Perhitungan dilakukan di dalam kunci transaksi oleh store (data terbaru).
	ret, err := s.Store.CreateReturn(r.Context(), scopeOf(c), r.PathValue("id"), in.ID,
		func(t domain.Transaction) (domain.Return, error) {
			items, amount, err := domain.PlanReturn(t, in.Kind, in.Items)
			if err != nil {
				return domain.Return{}, err
			}
			return domain.Return{
				ID: in.ID, TransactionID: t.ID, Kind: in.Kind, Items: items, Reason: in.Reason,
				Amount: amount, RequestedBy: c.Sub, ApprovedBy: approver.ID,
			}, nil
		})
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 201, map[string]any{"id": ret.ID, "amount": ret.Amount, "approved_by": approver.Name})
}

func (s *Server) findApprover(r *http.Request, c auth.Claims, pin string) (domain.User, bool) {
	if pin == "" {
		return domain.User{}, false
	}
	ms, err := s.Store.Managers(r.Context(), c.Tenant)
	if err != nil {
		return domain.User{}, false
	}
	for _, m := range ms {
		if m.PinHash != "" && auth.Verify(pin, m.PinHash) {
			return m, true
		}
	}
	return domain.User{}, false
}
