package api_test

import (
	"testing"

	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
)

func (e *env) loginAs(email, password string) (int, map[string]any) {
	e.t.Helper()
	return e.do("POST", "/v1/auth/login", "", map[string]string{"email": email, "password": password})
}

func (e *env) userID(owner, email string) string {
	e.t.Helper()
	_, out := e.do("GET", "/v1/users", owner, nil)
	for _, it := range out["items"].([]any) {
		m := it.(map[string]any)
		if m["email"] == email {
			return m["id"].(string)
		}
	}
	e.t.Fatalf("pengguna %s tidak ada", email)
	return ""
}

func TestTeamListAndPermissions(t *testing.T) {
	e := setup(t)
	owner, mgr, cashier := e.login("owner@kopisudut.id"), e.login("dimas@kopisudut.id"), e.login("sari@kopisudut.id")

	if code, _ := e.do("GET", "/v1/users", cashier, nil); code != 403 {
		t.Fatalf("kasir tidak boleh melihat tim: %d", code)
	}
	code, out := e.do("GET", "/v1/users", mgr, nil)
	items := out["items"].([]any)
	if code != 200 || len(items) != 3 {
		t.Fatalf("manajer boleh melihat: %d %v", code, out)
	}
	for _, it := range items {
		m := it.(map[string]any)
		for _, k := range []string{"password_hash", "pin_hash", "password", "pin"} {
			if _, has := m[k]; has {
				t.Fatalf("daftar tim membocorkan %s", k)
			}
		}
		if m["active"] != true {
			t.Fatalf("semua awalnya aktif: %v", m)
		}
	}
	// urut nama
	if items[0].(map[string]any)["name"] != "Dimas Prakoso" {
		t.Fatalf("urut nama: %v", items)
	}

	body := map[string]any{"name": "Budi", "email": "budi@kopisudut.id", "role": "cashier", "password": "sementara1"}
	for name, tok := range map[string]string{"kasir": cashier, "manajer": mgr} {
		if code, _ := e.do("POST", "/v1/users", tok, body); code != 403 {
			t.Fatalf("%s tidak boleh membuat akun: %d", name, code)
		}
	}
	id := e.userID(owner, "sari@kopisudut.id")
	for name, tok := range map[string]string{"kasir": cashier, "manajer": mgr} {
		if code, _ := e.do("PATCH", "/v1/users/"+id, tok, map[string]any{"name": "X"}); code != 403 {
			t.Fatalf("%s tidak boleh mengubah akun: %d", name, code)
		}
	}
}

func TestTeamCreateUserAndFirstLogin(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")

	bad := []map[string]any{
		{"name": "", "email": "a@b.id", "role": "cashier", "password": "sementara1"},
		{"name": "A", "email": "bukan-email", "role": "cashier", "password": "sementara1"},
		{"name": "A", "email": "a@b.id", "role": "admin", "password": "sementara1"},
		{"name": "A", "email": "a@b.id", "role": "cashier", "password": "pendek"},
		{"name": "A", "email": "a@b.id", "role": "manager", "password": "sementara1", "pin": "12"},
	}
	for i, b := range bad {
		if code, out := e.do("POST", "/v1/users", owner, b); code != 422 {
			t.Fatalf("kasus %d harus 422: %d %v", i, code, out)
		}
	}

	code, out := e.do("POST", "/v1/users", owner, map[string]any{
		"name": " Budi ", "email": "budi@kopisudut.id", "role": "manager", "password": "sementara1", "pin": "4321"})
	if code != 201 || out["name"] != "Budi" || out["role"] != "manager" ||
		out["has_pin"] != true || out["must_change_password"] != true || out["active"] != true {
		t.Fatalf("buat akun: %d %v", code, out)
	}
	if code, _ := e.do("POST", "/v1/users", owner, map[string]any{
		"name": "Budi 2", "email": "BUDI@kopisudut.id", "role": "cashier", "password": "sementara1"}); code != 409 {
		t.Fatalf("email kembar (beda huruf besar) harus 409: %d", code)
	}

	code, login := e.loginAs("budi@kopisudut.id", "sementara1")
	if code != 200 {
		t.Fatalf("akun baru bisa masuk: %d %v", code, login)
	}
	u := login["user"].(map[string]any)
	if u["must_change_password"] != true || u["tenant_id"] == "" {
		t.Fatalf("harus ditandai wajib ganti kata sandi: %v", u)
	}

	// PIN akun baru dipakai untuk menyetujui retur (manajer).
	cashier := e.login("sari@kopisudut.id")
	pid, price := e.firstProduct(cashier)
	txn := e.pushSale(cashier, pid, price, 1)
	if code, out := e.do("POST", "/v1/transactions/"+txn+"/returns", cashier, map[string]any{
		"kind": "partial", "reason": "x", "manager_pin": "4321",
		"items": []map[string]any{{"product_id": pid, "qty": 1}}}); code != 200 && code != 201 {
		t.Fatalf("PIN manajer baru harus berlaku: %d %v", code, out)
	}
}

func TestChangeOwnPassword(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	e.do("POST", "/v1/users", owner, map[string]any{
		"name": "Budi", "email": "budi@kopisudut.id", "role": "cashier", "password": "sementara1"})
	_, first := e.loginAs("budi@kopisudut.id", "sementara1")
	tok, oldRefresh := first["access_token"].(string), first["refresh_token"].(string)

	for name, body := range map[string]map[string]any{
		"salah":  {"current_password": "salah-salah", "new_password": "barubaru123"},
		"sama":   {"current_password": "sementara1", "new_password": "sementara1"},
		"pendek": {"current_password": "sementara1", "new_password": "pendek"},
	} {
		if code, _ := e.do("POST", "/v1/me/password", tok, body); code == 200 {
			t.Fatalf("kasus %s tidak boleh berhasil", name)
		}
	}
	if code, _ := e.do("POST", "/v1/me/password", "", map[string]any{}); code != 401 {
		t.Fatalf("tanpa token harus 401: %d", code)
	}

	code, out := e.do("POST", "/v1/me/password", tok, map[string]any{"current_password": "sementara1", "new_password": "barubaru123"})
	if code != 200 || out["access_token"] == nil || out["user"].(map[string]any)["must_change_password"] != false {
		t.Fatalf("ganti kata sandi: %d %v", code, out)
	}
	if code, _ := e.loginAs("budi@kopisudut.id", "sementara1"); code != 401 {
		t.Fatalf("kata sandi lama harus ditolak: %d", code)
	}
	if code, _ := e.loginAs("budi@kopisudut.id", "barubaru123"); code != 200 {
		t.Fatalf("kata sandi baru harus bisa: %d", code)
	}
	if code, _ := e.do("POST", "/v1/auth/refresh", "", map[string]any{"refresh_token": oldRefresh}); code == 200 {
		t.Fatal("refresh token sebelum ganti kata sandi harus dicabut")
	}
	// sesi baru yang dikembalikan tetap bisa dipakai
	if code, _ := e.do("GET", "/v1/me", out["access_token"].(string), nil); code != 200 {
		t.Fatalf("sesi baru harus aktif: %d", code)
	}
}

func TestTeamDeactivateCutsOffAtOnce(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	_, login := e.loginAs("sari@kopisudut.id", "rahasia123")
	tok, refresh := login["access_token"].(string), login["refresh_token"].(string)
	id := e.userID(owner, "sari@kopisudut.id")

	if code, _ := e.do("GET", "/v1/profile", tok, nil); code != 200 {
		t.Fatalf("awalnya bisa: %d", code)
	}
	code, out := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"active": false})
	if code != 200 || out["active"] != false {
		t.Fatalf("nonaktifkan: %d %v", code, out)
	}
	// token akses yang masih berlaku langsung ditolak
	if code, _ := e.do("GET", "/v1/profile", tok, nil); code != 401 {
		t.Fatalf("token akun nonaktif harus 401: %d", code)
	}
	if code, _ := e.loginAs("sari@kopisudut.id", "rahasia123"); code != 401 {
		t.Fatalf("akun nonaktif tidak boleh masuk: %d", code)
	}
	if code, _ := e.do("POST", "/v1/auth/refresh", "", map[string]any{"refresh_token": refresh}); code == 200 {
		t.Fatal("refresh akun nonaktif harus ditolak")
	}
	// tetap tampil di daftar sebagai nonaktif, dan bisa diaktifkan lagi
	if _, out := e.do("GET", "/v1/users", owner, nil); len(out["items"].([]any)) != 3 {
		t.Fatalf("akun nonaktif tetap ada di daftar: %v", out)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"active": true}); code != 200 {
		t.Fatalf("aktifkan kembali: %d", code)
	}
	if code, _ := e.loginAs("sari@kopisudut.id", "rahasia123"); code != 200 {
		t.Fatalf("akun aktif kembali bisa masuk: %d", code)
	}
}

func TestTeamRoleChangeAppliesImmediately(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	cashier := e.login("sari@kopisudut.id")
	id := e.userID(owner, "sari@kopisudut.id")

	if code, _ := e.do("GET", "/v1/audit", cashier, nil); code != 403 {
		t.Fatalf("kasir tidak boleh membaca audit: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"role": "manager"}); code != 200 {
		t.Fatalf("naikkan peran: %d", code)
	}
	// token lama (claim cashier) langsung memakai peran baru
	if code, _ := e.do("GET", "/v1/audit", cashier, nil); code != 200 {
		t.Fatalf("peran baru berlaku seketika: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"role": "cashier"}); code != 200 {
		t.Fatalf("turunkan peran: %d", code)
	}
	if code, _ := e.do("GET", "/v1/audit", cashier, nil); code != 403 {
		t.Fatalf("turun peran berlaku seketika: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"role": "dewa"}); code != 422 {
		t.Fatalf("peran tak dikenal: %d", code)
	}
}

func TestTeamOwnerSafeguards(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	self := e.userID(owner, "owner@kopisudut.id")

	for name, body := range map[string]map[string]any{
		"nonaktif sendiri": {"active": false},
		"turun peran":      {"role": "manager"},
	} {
		if code, out := e.do("PATCH", "/v1/users/"+self, owner, body); code != 422 {
			t.Fatalf("%s harus 422: %d %v", name, code, out)
		}
	}
	// ubah nama sendiri tetap boleh
	if code, _ := e.do("PATCH", "/v1/users/"+self, owner, map[string]any{"name": "Rina R"}); code != 200 {
		t.Fatalf("ganti nama sendiri: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+self, owner, map[string]any{}); code != 422 {
		t.Fatalf("patch kosong: %d", code)
	}

	// Owner kedua: boleh ada. Owner kedua menonaktifkan owner pertama (bukan dirinya) boleh,
	// tetapi owner terakhir tidak bisa dinonaktifkan oleh siapa pun.
	e.do("POST", "/v1/users", owner, map[string]any{
		"name": "Owner Dua", "email": "dua@kopisudut.id", "role": "owner", "password": "sementara1"})
	_, l := e.loginAs("dua@kopisudut.id", "sementara1")
	two := l["access_token"].(string)
	twoID := e.userID(owner, "dua@kopisudut.id")

	if code, _ := e.do("PATCH", "/v1/users/"+self, two, map[string]any{"active": false}); code != 200 {
		t.Fatalf("owner kedua menonaktifkan owner pertama: %d", code)
	}
	// owner pertama kini nonaktif; tokennya mati. Owner kedua = satu-satunya owner aktif.
	if code, _ := e.do("GET", "/v1/users", owner, nil); code != 401 {
		t.Fatalf("owner nonaktif ditolak: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+twoID, two, map[string]any{"active": false}); code != 422 {
		t.Fatalf("diri sendiri tetap dilarang: %d", code)
	}
	// menurunkan owner nonaktif terakhir-lainnya tidak mengurangi owner aktif: boleh
	if code, _ := e.do("PATCH", "/v1/users/"+self, two, map[string]any{"role": "manager"}); code != 200 {
		t.Fatalf("turunkan owner nonaktif: %d", code)
	}
}

func TestTeamResetPasswordAndPin(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	_, l := e.loginAs("dimas@kopisudut.id", "rahasia123")
	refresh := l["refresh_token"].(string)
	id := e.userID(owner, "dimas@kopisudut.id")

	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"password": "pendek"}); code != 422 {
		t.Fatalf("kata sandi pendek: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"pin": "abcd"}); code != 422 {
		t.Fatalf("PIN bukan angka: %d", code)
	}
	code, out := e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"password": "resetbaru1", "pin": "9876"})
	if code != 200 || out["must_change_password"] != true {
		t.Fatalf("reset: %d %v", code, out)
	}
	if code, _ := e.loginAs("dimas@kopisudut.id", "rahasia123"); code != 401 {
		t.Fatalf("kata sandi lama mati: %d", code)
	}
	code, nl := e.loginAs("dimas@kopisudut.id", "resetbaru1")
	if code != 200 || nl["user"].(map[string]any)["must_change_password"] != true {
		t.Fatalf("kata sandi baru: %d %v", code, nl)
	}
	if code, _ := e.do("POST", "/v1/auth/refresh", "", map[string]any{"refresh_token": refresh}); code == 200 {
		t.Fatal("refresh lama harus dicabut setelah reset")
	}
}

func TestTeamTenantIsolation(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	pw, _ := auth.Hash("rahasia123")
	other := "99999999-9999-4999-8999-999999999999"
	e.st.AddUser(domain.User{ID: domain.NewUUID(), TenantID: other, BranchID: domain.NewUUID(),
		Name: "Lain", Email: "lain@toko.id", Role: domain.RoleOwner, PasswordHash: pw})
	lain := e.login("lain@toko.id")
	sari := e.userID(owner, "sari@kopisudut.id")

	if _, out := e.do("GET", "/v1/users", lain, nil); len(out["items"].([]any)) != 1 {
		t.Fatalf("tenant lain hanya melihat timnya sendiri: %v", out)
	}
	if code, _ := e.do("PATCH", "/v1/users/"+sari, lain, map[string]any{"active": false}); code != 404 {
		t.Fatalf("lintas tenant harus 404: %d", code)
	}
	if code, _ := e.do("PATCH", "/v1/users/bukan-uuid", owner, map[string]any{"name": "x"}); code != 404 {
		t.Fatalf("id tidak valid harus 404: %d", code)
	}
	if code, _ := e.loginAs("sari@kopisudut.id", "rahasia123"); code != 200 {
		t.Fatalf("Sari tidak boleh terpengaruh: %d", code)
	}
}

func TestTeamChangesAreAudited(t *testing.T) {
	e := setup(t)
	owner := e.login("owner@kopisudut.id")
	e.do("POST", "/v1/users", owner, map[string]any{
		"name": "Budi", "email": "budi@kopisudut.id", "role": "cashier", "password": "sementara1"})
	id := e.userID(owner, "budi@kopisudut.id")
	e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"role": "manager"})
	e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"active": false})
	e.do("PATCH", "/v1/users/"+id, owner, map[string]any{"password": "resetbaru1"})

	_, out := e.do("GET", "/v1/audit", owner, nil)
	items := out["items"].([]any)
	var got []string
	for _, it := range items {
		m := it.(map[string]any)
		got = append(got, m["action"].(string))
		if m["actor"] != "Rina Owner" || m["entity"] != "user" || m["entity_id"] != id {
			t.Fatalf("pelaku/entitas salah: %v", m)
		}
	}
	want := []string{"user.reset_password", "user.deactivate", "user.role", "user.create"}
	if len(got) != len(want) {
		t.Fatalf("audit = %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("audit = %v, want %v", got, want)
		}
	}
	role := items[2].(map[string]any)["meta"].(map[string]any)
	if role["from"] != "cashier" || role["to"] != "manager" || role["email"] != "budi@kopisudut.id" {
		t.Fatalf("meta peran: %v", role)
	}
	// kata sandi tidak boleh masuk meta
	for _, it := range items {
		for k := range it.(map[string]any)["meta"].(map[string]any) {
			if k == "password" || k == "password_hash" {
				t.Fatalf("meta membocorkan %s", k)
			}
		}
	}
}
