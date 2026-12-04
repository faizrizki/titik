package pg

import (
	"context"
	"errors"
	"os"
	"sync"
	"testing"

	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

// freshTenant membuat tenant kosong supaya aturan "minimal satu owner" bisa diuji
// tanpa menyentuh akun seed yang dipakai test lain.
func freshTenant(t *testing.T) (*Store, string) {
	t.Helper()
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL tidak di-set")
	}
	ctx := context.Background()
	s, err := Open(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	if err := s.Migrate(ctx); err != nil {
		t.Fatal(err)
	}
	var tenant string
	if err := s.pool.QueryRow(ctx, `INSERT INTO tenants (name) VALUES ('Uji tim') RETURNING id::text`).Scan(&tenant); err != nil {
		t.Fatal(err)
	}
	return s, tenant
}

func mkUser(t *testing.T, s *Store, tenant, actor, role string) domain.User {
	t.Helper()
	u, err := s.CreateUser(context.Background(), actor, domain.User{
		TenantID: tenant, Name: "U " + role, Email: domain.NewUUID()[:8] + "@uji.id",
		Role: domain.Role(role), PasswordHash: "hash", MustChangePassword: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestTeamLifecycleOnPostgres(t *testing.T) {
	s, tenant := freshTenant(t)
	ctx := context.Background()
	owner := mkUser(t, s, tenant, "", "owner")
	cashier := mkUser(t, s, tenant, owner.ID, "cashier")

	if !cashier.MustChangePassword || cashier.Disabled {
		t.Fatalf("akun baru: %+v", cashier)
	}
	if _, err := s.CreateUser(ctx, owner.ID, domain.User{TenantID: tenant, Name: "Dup", Email: cashier.Email, Role: domain.RoleCashier, PasswordHash: "h"}); !errors.Is(err, store.ErrConflict) {
		t.Fatalf("email kembar: %v", err)
	}

	list, err := s.ListUsers(ctx, tenant)
	if err != nil || len(list) != 2 {
		t.Fatalf("daftar: %d %v", len(list), err)
	}

	role, off := domain.RoleManager, true
	nu, err := s.UpdateUser(ctx, tenant, owner.ID, cashier.ID, store.UserPatch{Role: &role, Disabled: &off})
	if err != nil || nu.Role != domain.RoleManager || !nu.Disabled {
		t.Fatalf("ubah: %+v %v", nu, err)
	}
	if _, err := s.UserByID(ctx, cashier.ID); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("akun nonaktif tidak boleh ditemukan UserByID: %v", err)
	}
	if _, err := s.UserByEmail(ctx, cashier.Email); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("akun nonaktif tidak boleh bisa masuk: %v", err)
	}
	on := false
	if _, err := s.UpdateUser(ctx, tenant, owner.ID, cashier.ID, store.UserPatch{Disabled: &on}); err != nil {
		t.Fatal(err)
	}
	back, err := s.UserByID(ctx, cashier.ID)
	if err != nil || back.Role != domain.RoleManager {
		t.Fatalf("aktif kembali: %+v %v", back, err)
	}

	h := "hash-baru"
	if _, err := s.UpdateUser(ctx, tenant, owner.ID, cashier.ID, store.UserPatch{PasswordHash: &h}); err != nil {
		t.Fatal(err)
	}
	if err := s.ChangePassword(ctx, cashier.ID, "hash-final"); err != nil {
		t.Fatal(err)
	}
	got, _ := s.UserByID(ctx, cashier.ID)
	if got.PasswordHash != "hash-final" || got.MustChangePassword {
		t.Fatalf("ganti kata sandi: %+v", got)
	}

	// tenant lain tidak boleh menyentuh akun ini
	_, other := freshTenant(t)
	if _, err := s.UpdateUser(ctx, other, owner.ID, cashier.ID, store.UserPatch{Disabled: &off}); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("lintas tenant: %v", err)
	}
	if _, err := s.UpdateUser(ctx, tenant, owner.ID, "bukan-uuid", store.UserPatch{Disabled: &off}); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("id bukan uuid: %v", err)
	}

	// audit: urutan terbaru dulu, pelaku terisi
	log, err := s.AuditLog(ctx, tenant, 20)
	if err != nil {
		t.Fatal(err)
	}
	var actions []string
	for _, e := range log {
		actions = append(actions, e.Action)
		if e.Entity != "user" {
			t.Fatalf("entitas: %+v", e)
		}
	}
	want := []string{"user.reset_password", "user.activate", "user.deactivate", "user.role", "user.create", "user.create"}
	if len(actions) != len(want) {
		t.Fatalf("audit = %v, want %v", actions, want)
	}
	for i := range want {
		if actions[i] != want[i] {
			t.Fatalf("audit = %v, want %v", actions, want)
		}
	}
	if log[0].Actor != owner.Name || log[0].Meta["email"] != cashier.Email {
		t.Fatalf("entri: %+v", log[0])
	}
}

func TestTeamSelfAndLastOwnerRulesOnPostgres(t *testing.T) {
	s, tenant := freshTenant(t)
	ctx := context.Background()
	a := mkUser(t, s, tenant, "", "owner")
	off, mgr := true, domain.RoleManager

	for name, p := range map[string]store.UserPatch{
		"nonaktif sendiri": {Disabled: &off},
		"turun peran":      {Role: &mgr},
	} {
		if _, err := s.UpdateUser(ctx, tenant, a.ID, a.ID, p); !errors.Is(err, domain.ErrInvalid) {
			t.Fatalf("%s harus ditolak: %v", name, err)
		}
	}
	// owner tunggal juga tidak bisa dinonaktifkan oleh manajer/akun lain
	m := mkUser(t, s, tenant, a.ID, "manager")
	if _, err := s.UpdateUser(ctx, tenant, m.ID, a.ID, store.UserPatch{Disabled: &off}); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("owner terakhir harus dilindungi: %v", err)
	}
	if _, err := s.UpdateUser(ctx, tenant, m.ID, a.ID, store.UserPatch{Role: &mgr}); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("owner terakhir tidak boleh diturunkan: %v", err)
	}
	if got, _ := s.UserByID(ctx, a.ID); got.Role != domain.RoleOwner || got.Disabled {
		t.Fatalf("owner harus utuh: %+v", got)
	}
}

// Dua owner saling menonaktifkan pada saat yang sama: tepat satu yang lolos, tenant
// tidak boleh berakhir tanpa owner aktif.
func TestTeamConcurrentOwnerDeactivationOnPostgres(t *testing.T) {
	s, tenant := freshTenant(t)
	ctx := context.Background()
	for i := 0; i < 10; i++ {
		a := mkUser(t, s, tenant, "", "owner")
		b := mkUser(t, s, tenant, a.ID, "owner")
		// owner lain dari putaran sebelumnya dinonaktifkan dulu agar hanya a dan b yang aktif
		list, _ := s.ListUsers(ctx, tenant)
		for _, u := range list {
			if u.Role == domain.RoleOwner && u.ID != a.ID && u.ID != b.ID && !u.Disabled {
				if _, err := s.pool.Exec(ctx, `UPDATE users SET active = false WHERE id = $1`, u.ID); err != nil {
					t.Fatal(err)
				}
			}
		}
		off := true
		var wg sync.WaitGroup
		errs := make([]error, 2)
		pairs := [][2]string{{a.ID, b.ID}, {b.ID, a.ID}} // {pelaku, target}
		for i, p := range pairs {
			wg.Add(1)
			go func() {
				defer wg.Done()
				_, errs[i] = s.UpdateUser(ctx, tenant, p[0], p[1], store.UserPatch{Disabled: &off})
			}()
		}
		wg.Wait()
		ok := 0
		for _, e := range errs {
			if e == nil {
				ok++
			} else if !errors.Is(e, domain.ErrInvalid) {
				t.Fatalf("galat tak terduga: %v", e)
			}
		}
		var active int
		if err := s.pool.QueryRow(ctx, `SELECT count(*) FROM users WHERE tenant_id=$1 AND role='owner' AND active`, tenant).Scan(&active); err != nil {
			t.Fatal(err)
		}
		if ok != 1 || active != 1 {
			t.Fatalf("putaran %d: berhasil=%d owner aktif=%d (errs=%v)", i, ok, active, errs)
		}
	}
}
