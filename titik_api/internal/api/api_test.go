package api_test

import (
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
	"time"

	"github.com/titik-pos/titik-api/internal/api"
	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store/mem"
)

type env struct {
	t   *testing.T
	srv *httptest.Server
	st  *mem.Store
}

func setup(t *testing.T) *env {
	st := mem.New()
	if _, _, err := st.Seed(); err != nil {
		t.Fatal(err)
	}
	s := api.New(st, []byte("test-secret-test-secret-test-secret"), slog.New(slog.NewTextHandler(io.Discard, nil)))
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return &env{t, ts, st}
}

func (e *env) do(method, path, token string, body any) (int, map[string]any) {
	e.t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, e.srv.URL+path, rd)
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatal(err)
	}
	defer res.Body.Close()
	var out map[string]any
	_ = json.NewDecoder(res.Body).Decode(&out)
	return res.StatusCode, out
}

func (e *env) login(email string) string {
	e.t.Helper()
	code, out := e.do("POST", "/v1/auth/login", "", map[string]string{"email": email, "password": "rahasia123"})
	if code != 200 {
		e.t.Fatalf("login %s: %d %v", email, code, out)
	}
	return out["access_token"].(string)
}

func TestLogin(t *testing.T) {
	e := setup(t)
	if code, _ := e.do("POST", "/v1/auth/login", "", map[string]string{"email": "sari@kopisudut.id", "password": "salah"}); code != 401 {
		t.Fatalf("password salah harus 401, dapat %d", code)
	}
	if code, _ := e.do("POST", "/v1/auth/login", "", map[string]string{"email": "tidak@ada.id", "password": "x"}); code != 401 {
		t.Fatalf("email tak dikenal harus 401, dapat %d", code)
	}
	if tok := e.login("sari@kopisudut.id"); tok == "" {
		t.Fatal("token kosong")
	}
}

func TestAuthRequired(t *testing.T) {
	e := setup(t)
	if code, _ := e.do("GET", "/v1/products", "", nil); code != 401 {
		t.Fatalf("tanpa token harus 401, dapat %d", code)
	}
	if code, _ := e.do("GET", "/v1/products", "sampah.token.x", nil); code != 401 {
		t.Fatalf("token rusak harus 401, dapat %d", code)
	}
}

func TestExpiredToken(t *testing.T) {
	e := setup(t)
	old, _ := auth.Issue([]byte("test-secret-test-secret-test-secret"), auth.Claims{Sub: "x", Tenant: "t", Role: "cashier"}, time.Second, time.Now().Add(-time.Hour))
	if code, _ := e.do("GET", "/v1/products", old, nil); code != 401 {
		t.Fatalf("token kedaluwarsa harus 401, dapat %d", code)
	}
}

func TestProfile(t *testing.T) {
	e := setup(t)
	if code, _ := e.do("GET", "/v1/profile", "", nil); code != 401 {
		t.Fatalf("tanpa token harus 401, dapat %d", code)
	}
	code, out := e.do("GET", "/v1/profile", e.login("sari@kopisudut.id"), nil)
	if code != 200 || out["business_name"] != "Kopi Sudut" || out["branch_name"] != "Sudut Dipatiukur" {
		t.Fatalf("profil salah: %d %v", code, out)
	}
	if out["tax_bps"].(float64) != 0 {
		t.Fatalf("pajak seed harus 0: %v", out["tax_bps"])
	}
}

func TestCatalogRBAC(t *testing.T) {
	e := setup(t)
	body := map[string]any{"sku": "TES-001", "name": "Produk uji", "price": 10000, "initial_stock": 5}
	if code, _ := e.do("POST", "/v1/products", e.login("sari@kopisudut.id"), body); code != 403 {
		t.Fatalf("kasir tidak boleh membuat produk, dapat %d", code)
	}
	mgr := e.login("dimas@kopisudut.id")
	if code, _ := e.do("POST", "/v1/products", mgr, body); code != 201 {
		t.Fatalf("manajer boleh membuat produk, dapat %d", code)
	}
	if code, _ := e.do("POST", "/v1/products", mgr, body); code != 409 {
		t.Fatalf("SKU kembar harus 409, dapat %d", code)
	}
}

// pull menghasilkan produk + stok; dipakai helper untuk mengirim transaksi.
func (e *env) firstProduct(tok string) (id string, price int64) {
	_, out := e.do("GET", "/v1/sync/pull", tok, nil)
	p := out["products"].([]any)[0].(map[string]any)
	return p["id"].(string), int64(p["price"].(float64))
}

func sale(shiftID, prodID string, price int64, qty int) map[string]any {
	id := domain.NewUUID()
	return map[string]any{
		"id": id, "shift_id": shiftID, "number": "TRX-0001", "method": "cash",
		"discount": 0, "paid": price * int64(qty), "created_at": time.Now().UTC(),
		"lines": []map[string]any{{"product_id": prodID, "qty": qty, "unit_price": price}},
	}
}

func TestSyncIdempotentAndStock(t *testing.T) {
	e := setup(t)
	tok := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(tok)
	_, before := e.do("GET", "/v1/stock", tok, nil)
	was := before["levels"].(map[string]any)[pid].(float64)

	shiftID := domain.NewUUID()
	shiftOp := map[string]any{"op_id": domain.NewUUID(), "type": "shift.open",
		"payload": map[string]any{"id": shiftID, "opening_cash": 200000, "opened_at": time.Now().UTC()}}
	s := sale(shiftID, pid, price, 2)
	saleOp := map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": s}

	push := func(ops ...any) []any {
		code, out := e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": ops})
		if code != 200 {
			t.Fatalf("push: %d %v", code, out)
		}
		return out["results"].([]any)
	}
	status := func(r any) string { return r.(map[string]any)["status"].(string) }

	res := push(shiftOp, saleOp)
	if status(res[0]) != "applied" || status(res[1]) != "applied" {
		t.Fatalf("harus applied: %v", res)
	}
	// Kirim ulang (jaringan putus sebelum ack): tidak boleh ganda.
	res = push(shiftOp, saleOp)
	if status(res[0]) != "duplicate" || status(res[1]) != "duplicate" {
		t.Fatalf("harus duplicate: %v", res)
	}
	_, after := e.do("GET", "/v1/stock", tok, nil)
	now := after["levels"].(map[string]any)[pid].(float64)
	if now != was-2 {
		t.Fatalf("stok harus berkurang 2 sekali saja: %v -> %v", was, now)
	}
	_, list := e.do("GET", "/v1/transactions", tok, nil)
	if n := len(list["items"].([]any)); n != 1 {
		t.Fatalf("harus 1 transaksi, dapat %d", n)
	}
}

func TestSyncRejects(t *testing.T) {
	e := setup(t)
	tok := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(tok)

	// shift belum dikenal -> retryable
	op := map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": sale(domain.NewUUID(), pid, price, 1)}
	// uang kurang -> ditolak permanen
	bad := sale(domain.NewUUID(), pid, price, 1)
	bad["paid"] = 1
	op2 := map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": bad}
	op3 := map[string]any{"op_id": domain.NewUUID(), "type": "bukan.tipe", "payload": map[string]any{}}

	_, out := e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": []any{op, op2, op3}})
	r := out["results"].([]any)
	if m := r[0].(map[string]any); m["code"] != "shift_missing" || m["retryable"] != true {
		t.Fatalf("op1: %v", m)
	}
	if m := r[1].(map[string]any); m["status"] != "rejected" || m["retryable"] != false {
		t.Fatalf("op2: %v", m)
	}
	if m := r[2].(map[string]any); m["status"] != "rejected" {
		t.Fatalf("op3: %v", m)
	}
}

func TestReturnNeedsManagerPIN(t *testing.T) {
	e := setup(t)
	tok := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(tok)
	shiftID := domain.NewUUID()
	s := sale(shiftID, pid, price, 3)
	e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": []any{
		map[string]any{"op_id": domain.NewUUID(), "type": "shift.open", "payload": map[string]any{"id": shiftID, "opening_cash": 0, "opened_at": time.Now().UTC()}},
		map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": s},
	}})
	path := "/v1/transactions/" + s["id"].(string) + "/returns"
	body := func(pin string) map[string]any {
		return map[string]any{"kind": "partial", "reason": "Salah input", "manager_pin": pin,
			"items": []map[string]any{{"product_id": pid, "qty": 1}}}
	}
	if code, _ := e.do("POST", path, tok, body("0000")); code != 403 {
		t.Fatalf("PIN salah harus 403, dapat %d", code)
	}
	code, out := e.do("POST", path, tok, body("1234"))
	if code != 201 || int64(out["amount"].(float64)) != price {
		t.Fatalf("retur: %d %v", code, out)
	}
	// melebihi qty terjual
	over := body("1234")
	over["items"] = []map[string]any{{"product_id": pid, "qty": 3}}
	if code, _ := e.do("POST", path, tok, over); code != 422 {
		t.Fatalf("retur melebihi nilai harus 422, dapat %d", code)
	}
	_, tx := e.do("GET", "/v1/transactions/"+s["id"].(string), tok, nil)
	if tx["status"] != "returned" {
		t.Fatalf("status harus returned: %v", tx["status"])
	}
	if len(e.st.Audit) != 1 {
		t.Fatalf("harus ada 1 catatan audit, dapat %d", len(e.st.Audit))
	}
}

func TestTenantIsolation(t *testing.T) {
	e := setup(t)
	tok := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(tok)
	shiftID := domain.NewUUID()
	s := sale(shiftID, pid, price, 1)
	e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": []any{
		map[string]any{"op_id": domain.NewUUID(), "type": "shift.open", "payload": map[string]any{"id": shiftID, "opening_cash": 0, "opened_at": time.Now().UTC()}},
		map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": s},
	}})
	// user dari tenant lain
	pw, _ := auth.Hash("rahasia123")
	e.st.AddUser(domain.User{ID: domain.NewUUID(), TenantID: "99999999-9999-4999-8999-999999999999", BranchID: domain.NewUUID(), Name: "Lain", Email: "lain@toko.id", Role: domain.RoleOwner, PasswordHash: pw})
	other := e.login("lain@toko.id")
	if code, _ := e.do("GET", "/v1/transactions/"+s["id"].(string), other, nil); code != 404 {
		t.Fatalf("tenant lain harus 404, dapat %d", code)
	}
	_, out := e.do("GET", "/v1/products", other, nil)
	if n := len(out["items"].([]any)); n != 0 {
		t.Fatalf("tenant lain tidak boleh melihat produk, dapat %d", n)
	}
}

func (e *env) loginFull(email string) map[string]any {
	e.t.Helper()
	code, out := e.do("POST", "/v1/auth/login", "", map[string]string{"email": email, "password": "rahasia123"})
	if code != 200 {
		e.t.Fatalf("login: %d %v", code, out)
	}
	return out
}

func TestRefreshRotation(t *testing.T) {
	e := setup(t)
	l := e.loginFull("sari@kopisudut.id")
	r1, _ := l["refresh_token"].(string)
	if r1 == "" {
		t.Fatal("login harus mengembalikan refresh_token")
	}

	code, out := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": r1})
	if code != 200 {
		t.Fatalf("refresh: %d %v", code, out)
	}
	r2, acc2 := out["refresh_token"].(string), out["access_token"].(string)
	if r2 == "" || r2 == r1 {
		t.Fatal("refresh token harus berganti (rotasi)")
	}
	if c, _ := e.do("GET", "/v1/me", acc2, nil); c != 200 {
		t.Fatalf("access token baru harus berlaku, dapat %d", c)
	}

	// Memakai ulang token lama = pencurian: ditolak dan SEMUA sesi pengguna dicabut.
	if c, o := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": r1}); c != 401 {
		t.Fatalf("token lama harus 401, dapat %d %v", c, o)
	}
	if c, _ := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": r2}); c != 401 {
		t.Fatalf("token baru ikut dicabut setelah pemakaian ulang, dapat %d", c)
	}
}

func TestRefreshUnknownAndLogout(t *testing.T) {
	e := setup(t)
	if c, _ := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": "ngawur"}); c != 401 {
		t.Fatalf("token tak dikenal harus 401, dapat %d", c)
	}
	r := e.loginFull("sari@kopisudut.id")["refresh_token"].(string)
	if c, _ := e.do("POST", "/v1/auth/logout", "", map[string]string{"refresh_token": r}); c != 204 {
		t.Fatalf("logout harus 204, dapat %d", c)
	}
	if c, _ := e.do("POST", "/v1/auth/refresh", "", map[string]string{"refresh_token": r}); c != 401 {
		t.Fatalf("setelah logout refresh harus 401, dapat %d", c)
	}
}

// pushSale: kasir mengirim shift + satu transaksi; mengembalikan id transaksi.
func (e *env) pushSale(tok, pid string, price int64, qty int) string {
	e.t.Helper()
	shiftID := domain.NewUUID()
	s := sale(shiftID, pid, price, qty)
	code, out := e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": []any{
		map[string]any{"op_id": domain.NewUUID(), "type": "shift.open", "payload": map[string]any{"id": shiftID, "opening_cash": 0, "opened_at": time.Now().UTC()}},
		map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": s},
	}})
	if code != 200 {
		e.t.Fatalf("push: %d %v", code, out)
	}
	return s["id"].(string)
}

func TestTransactionDeltaPull(t *testing.T) {
	e := setup(t)
	cashier := e.login("sari@kopisudut.id")
	manager := e.login("dimas@kopisudut.id")
	owner := e.login("owner@kopisudut.id")
	pid, price := e.firstProduct(cashier)

	id1 := e.pushSale(cashier, pid, price, 2)

	// Kasir tidak boleh membaca penjualan semua kasir lewat mode delta.
	if code, _ := e.do("GET", "/v1/transactions?since_rev=0", cashier, nil); code != 403 {
		t.Fatalf("kasir harus 403, dapat %d", code)
	}

	// Manajer di perangkat lain menerima transaksi beserta nama kasir dan nama produk.
	code, out := e.do("GET", "/v1/transactions?since_rev=0", manager, nil)
	if code != 200 {
		t.Fatalf("manajer: %d %v", code, out)
	}
	items := out["items"].([]any)
	if len(items) != 1 || out["has_more"] != false {
		t.Fatalf("harus 1 transaksi: %v", out)
	}
	tx := items[0].(map[string]any)
	if tx["id"] != id1 || tx["cashier_name"] != "Sari Lestari" {
		t.Fatalf("transaksi/kasir salah: %v", tx)
	}
	if ln := tx["lines"].([]any)[0].(map[string]any); ln["name"] == nil || ln["name"] == "" {
		t.Fatalf("nama produk harus ikut: %v", ln)
	}
	rev1 := out["rev"].(float64)
	if rev1 <= 0 || tx["rev"].(float64) != rev1 {
		t.Fatalf("rev salah: %v", out)
	}

	// Tanpa perubahan baru: kosong, kursor tetap.
	_, out = e.do("GET", "/v1/transactions?since_rev="+itoa(rev1), owner, nil)
	if len(out["items"].([]any)) != 0 || out["rev"].(float64) != rev1 {
		t.Fatalf("harus kosong dengan kursor sama: %v", out)
	}

	// Retur mengubah status -> muncul lagi di delta dengan rev lebih tinggi.
	path := "/v1/transactions/" + id1 + "/returns"
	if code, o := e.do("POST", path, cashier, map[string]any{"kind": "partial", "reason": "Salah input", "manager_pin": "1234",
		"items": []map[string]any{{"product_id": pid, "qty": 1}}}); code != 201 {
		t.Fatalf("retur: %d %v", code, o)
	}
	_, out = e.do("GET", "/v1/transactions?since_rev="+itoa(rev1), manager, nil)
	items = out["items"].([]any)
	if len(items) != 1 {
		t.Fatalf("retur harus muncul di delta: %v", out)
	}
	tx = items[0].(map[string]any)
	if tx["status"] != "returned" || int64(tx["refunded"].(float64)) != price || tx["rev"].(float64) <= rev1 {
		t.Fatalf("status/refunded/rev setelah retur salah: %v", tx)
	}
	rets, _ := tx["returns"].([]any)
	if len(rets) != 1 {
		t.Fatalf("riwayat retur harus ikut: %v", tx["returns"])
	}
	ret := rets[0].(map[string]any)
	if ret["kind"] != "partial" || int64(ret["amount"].(float64)) != price || ret["created_at"] == nil ||
		len(ret["items"].([]any)) != 1 || ret["items"].([]any)[0].(map[string]any)["product_id"] != pid {
		t.Fatalf("isi retur salah: %v", ret)
	}

	// Paginasi: limit 1 dari dua transaksi.
	id2 := e.pushSale(cashier, pid, price, 1)
	_, out = e.do("GET", "/v1/transactions?since_rev=0&limit=1", manager, nil)
	if len(out["items"].([]any)) != 1 || out["has_more"] != true {
		t.Fatalf("halaman pertama harus has_more: %v", out)
	}
	_, out = e.do("GET", "/v1/transactions?since_rev="+itoa(out["rev"].(float64))+"&limit=1", manager, nil)
	if len(out["items"].([]any)) != 1 || out["has_more"] != false || out["items"].([]any)[0].(map[string]any)["id"] == nil {
		t.Fatalf("halaman kedua salah: %v (id2=%s)", out, id2)
	}
}

func TestTransactionDeltaTenantIsolation(t *testing.T) {
	e := setup(t)
	cashier := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(cashier)
	e.pushSale(cashier, pid, price, 1)
	pw, _ := auth.Hash("rahasia123")
	e.st.AddUser(domain.User{ID: domain.NewUUID(), TenantID: "99999999-9999-4999-8999-999999999999", BranchID: domain.NewUUID(), Name: "Lain", Email: "lain@toko.id", Role: domain.RoleOwner, PasswordHash: pw})
	code, out := e.do("GET", "/v1/transactions?since_rev=0", e.login("lain@toko.id"), nil)
	if code != 200 || len(out["items"].([]any)) != 0 {
		t.Fatalf("tenant lain tidak boleh melihat transaksi: %d %v", code, out)
	}
}

func itoa(f float64) string { return strconv.FormatInt(int64(f), 10) }

func TestStockAdjustmentAndMovements(t *testing.T) {
	e := setup(t)
	cashier := e.login("sari@kopisudut.id")
	mgr := e.login("dimas@kopisudut.id")
	pid, price := e.firstProduct(cashier)
	level := func() float64 {
		_, out := e.do("GET", "/v1/stock", cashier, nil)
		return out["levels"].(map[string]any)[pid].(float64)
	}
	start := level()

	adj := map[string]any{"product_id": pid, "delta": -3, "note": "rusak"}
	if code, _ := e.do("POST", "/v1/stock/adjustments", cashier, adj); code != 403 {
		t.Fatalf("kasir tidak boleh menyesuaikan stok: %d", code)
	}
	if code, _ := e.do("GET", "/v1/stock/movements", cashier, nil); code != 403 {
		t.Fatalf("kasir tidak boleh melihat riwayat: %d", code)
	}
	code, out := e.do("POST", "/v1/stock/adjustments", mgr, adj)
	if code != 200 || out["balance"].(float64) != start-3 || level() != start-3 {
		t.Fatalf("penyesuaian: %d %v", code, out)
	}
	for _, bad := range []map[string]any{
		{"product_id": pid, "delta": 0, "note": "x"},
		{"product_id": pid, "delta": 5, "note": " "},
		{"product_id": pid, "delta": -100000, "note": "habis"}, // saldo negatif
	} {
		if code, _ := e.do("POST", "/v1/stock/adjustments", mgr, bad); code != 422 {
			t.Fatalf("harus 422 untuk %v, dapat %d", bad, code)
		}
	}
	if code, _ := e.do("POST", "/v1/stock/adjustments", mgr,
		map[string]any{"product_id": domain.NewUUID(), "delta": 1, "note": "x"}); code != 404 {
		t.Fatalf("produk asing harus 404: %d", code)
	}

	e.pushSale(cashier, pid, price, 1)
	code, out = e.do("GET", "/v1/stock/movements?product_id="+pid, mgr, nil)
	items := out["items"].([]any)
	if code != 200 || len(items) < 2 {
		t.Fatalf("riwayat: %d %v", code, out)
	}
	if first := items[0].(map[string]any); first["reason"] != "sale" || first["delta"].(float64) != -1 {
		t.Fatalf("terbaru dulu: %v", first)
	}
	a := items[1].(map[string]any)
	if a["reason"] != "adjustment" || a["note"] != "rusak" || a["by"] != "Dimas Prakoso" {
		t.Fatalf("catatan penyesuaian: %v", a)
	}
}

func TestSaleTaxMustMatchTenantRate(t *testing.T) {
	e := setup(t)
	tok := e.login("sari@kopisudut.id")
	_, prof := e.do("GET", "/v1/profile", tok, nil)
	e.st.SetProfile(domain.Profile{
		TenantID: prof["tenant_id"].(string), BranchID: prof["branch_id"].(string),
		BusinessName: "Kopi Sudut", BranchName: "Sudut Dipatiukur", TaxBps: 1100,
	})
	pid, price := e.firstProduct(tok)
	shiftID := domain.NewUUID()
	push := func(tax int64) string {
		s := sale(shiftID, pid, price, 1)
		s["tax"] = tax
		s["paid"] = price + tax
		_, out := e.do("POST", "/v1/sync/push", tok, map[string]any{"ops": []any{
			map[string]any{"op_id": domain.NewUUID(), "type": "shift.open", "payload": map[string]any{"id": shiftID, "opening_cash": 0, "opened_at": time.Now().UTC()}},
			map[string]any{"op_id": domain.NewUUID(), "type": "transaction.create", "payload": s},
		}})
		return out["results"].([]any)[1].(map[string]any)["status"].(string)
	}
	want := (price*1100*2 + 10000) / 20000
	if st := push(want); st != "applied" {
		t.Fatalf("pajak benar harus diterima: %s", st)
	}
	if st := push(want + 1); st != "rejected" {
		t.Fatalf("pajak salah harus ditolak: %s", st)
	}
	if st := push(0); st != "rejected" {
		t.Fatalf("pajak nol saat tarif 11%% harus ditolak: %s", st)
	}
}

func TestCashierSeesOnlyOwnTransactions(t *testing.T) {
	e := setup(t)
	cashier := e.login("sari@kopisudut.id")
	mgr := e.login("dimas@kopisudut.id")
	pid, price := e.firstProduct(cashier)
	mine := e.pushSale(cashier, pid, price, 1)
	theirs := e.pushSale(mgr, pid, price, 1)

	_, out := e.do("GET", "/v1/transactions", cashier, nil)
	items := out["items"].([]any)
	if len(items) != 1 || items[0].(map[string]any)["id"] != mine {
		t.Fatalf("kasir hanya melihat miliknya: %v", items)
	}
	_, out = e.do("GET", "/v1/transactions", mgr, nil)
	if len(out["items"].([]any)) != 2 {
		t.Fatalf("manajer melihat semua: %v", out["items"])
	}
	if code, _ := e.do("GET", "/v1/transactions/"+theirs, cashier, nil); code != 404 {
		t.Fatalf("kasir membaca transaksi orang lain harus 404: %d", code)
	}
	if code, _ := e.do("GET", "/v1/transactions/"+mine, cashier, nil); code != 200 {
		t.Fatalf("transaksi sendiri harus 200: %d", code)
	}
}

func TestAuditLog(t *testing.T) {
	e := setup(t)
	cashier := e.login("sari@kopisudut.id")
	mgr := e.login("dimas@kopisudut.id")
	pid, price := e.firstProduct(cashier)
	txn := e.pushSale(cashier, pid, price, 2)

	if code, _ := e.do("GET", "/v1/audit", cashier, nil); code != 403 {
		t.Fatalf("kasir tidak boleh membaca audit: %d", code)
	}
	if code, out := e.do("GET", "/v1/audit", mgr, nil); code != 200 || len(out["items"].([]any)) != 0 {
		t.Fatalf("awalnya kosong: %d %v", code, out)
	}

	e.do("POST", "/v1/stock/adjustments", mgr, map[string]any{"product_id": pid, "delta": -2, "note": "rusak"})
	e.do("POST", "/v1/transactions/"+txn+"/returns", cashier, map[string]any{
		"kind": "partial", "reason": "salah", "manager_pin": "1234",
		"items": []map[string]any{{"product_id": pid, "qty": 1}}})

	code, out := e.do("GET", "/v1/audit", mgr, nil)
	items := out["items"].([]any)
	if code != 200 || len(items) != 2 {
		t.Fatalf("audit: %d %v", code, out)
	}
	first := items[0].(map[string]any)
	if first["action"] != "return.approve" || first["entity_id"] != txn || first["actor"] == "" ||
		first["meta"].(map[string]any)["reason"] != "salah" {
		t.Fatalf("terbaru = retur: %v", first)
	}
	second := items[1].(map[string]any)
	if second["action"] != "stock.adjust" || second["actor"] != "Dimas Prakoso" ||
		second["meta"].(map[string]any)["note"] != "rusak" {
		t.Fatalf("stok: %v", second)
	}

	pw, _ := auth.Hash("rahasia123")
	e.st.AddUser(domain.User{ID: domain.NewUUID(), TenantID: "99999999-9999-4999-8999-999999999999", BranchID: domain.NewUUID(), Name: "Lain", Email: "lain@toko.id", Role: domain.RoleOwner, PasswordHash: pw})
	if _, out := e.do("GET", "/v1/audit", e.login("lain@toko.id"), nil); len(out["items"].([]any)) != 0 {
		t.Fatalf("tenant lain tidak boleh melihat audit: %v", out)
	}
}
