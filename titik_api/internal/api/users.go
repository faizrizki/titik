package api

import (
	"net/http"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

// teamUserView: akun dalam daftar tim. Tidak pernah membawa hash apa pun.
type teamUserView struct {
	ID                 string      `json:"id"`
	Name               string      `json:"name"`
	Email              string      `json:"email"`
	Role               domain.Role `json:"role"`
	BranchID           string      `json:"branch_id"`
	Active             bool        `json:"active"`
	HasPIN             bool        `json:"has_pin"`
	MustChangePassword bool        `json:"must_change_password"`
}

func teamView(u domain.User) teamUserView {
	return teamUserView{u.ID, u.Name, u.Email, u.Role, u.BranchID, !u.Disabled, u.PinHash != "", u.MustChangePassword}
}

var (
	emailRe = regexp.MustCompile(`^[^\s@]+@[^\s@]+\.[^\s@]+$`)
	pinRe   = regexp.MustCompile(`^[0-9]{4,6}$`)
)

const (
	minPassword = 8
	maxPassword = 72 // batas praktis bcrypt-style; cegah input raksasa
)

func validName(n string) (string, bool) {
	n = strings.TrimSpace(n)
	return n, n != "" && utf8.RuneCountInString(n) <= 80
}

func validPassword(p string) bool {
	return len(p) >= minPassword && len(p) <= maxPassword
}

func requireOwner(w http.ResponseWriter, c auth.Claims) bool {
	if domain.Role(c.Role) != domain.RoleOwner {
		writeErr(w, 403, "forbidden", "hanya owner yang boleh mengelola tim")
		return false
	}
	return true
}

// GET /v1/users: owner dan manajer boleh melihat daftar.
func (s *Server) listUsers(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !domain.Role(c.Role).CanApprove() {
		writeErr(w, 403, "forbidden", "hanya owner/manajer yang boleh melihat tim")
		return
	}
	us, err := s.Store.ListUsers(r.Context(), c.Tenant)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	items := make([]teamUserView, 0, len(us))
	for _, u := range us {
		items = append(items, teamView(u))
	}
	writeJSON(w, 200, map[string]any{"items": items})
}

type createUserReq struct {
	Name     string      `json:"name"`
	Email    string      `json:"email"`
	Role     domain.Role `json:"role"`
	Password string      `json:"password"`
	PIN      string      `json:"pin"`
}

// POST /v1/users: owner membuat akun dengan kata sandi sementara.
func (s *Server) createUser(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !requireOwner(w, c) {
		return
	}
	var in createUserReq
	if !decode(w, r, &in) {
		return
	}
	name, ok := validName(in.Name)
	email := strings.TrimSpace(in.Email)
	switch {
	case !ok:
		writeErr(w, 422, "invalid", "nama wajib diisi (maks. 80 karakter)")
		return
	case len(email) > 254 || !emailRe.MatchString(email):
		writeErr(w, 422, "invalid", "email tidak valid")
		return
	case !in.Role.Valid():
		writeErr(w, 422, "invalid", "peran harus owner, manager, atau cashier")
		return
	case !validPassword(in.Password):
		writeErr(w, 422, "invalid", "kata sandi sementara minimal 8 karakter")
		return
	case in.PIN != "" && !pinRe.MatchString(in.PIN):
		writeErr(w, 422, "invalid", "PIN harus 4-6 angka")
		return
	}
	u := domain.User{
		TenantID: c.Tenant, BranchID: c.Branch, Name: name, Email: email, Role: in.Role,
		MustChangePassword: true,
	}
	var err error
	if u.PasswordHash, err = auth.Hash(in.Password); err != nil {
		s.storeErr(w, r, err)
		return
	}
	if in.PIN != "" {
		if u.PinHash, err = auth.Hash(in.PIN); err != nil {
			s.storeErr(w, r, err)
			return
		}
	}
	nu, err := s.Store.CreateUser(r.Context(), c.Sub, u)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	writeJSON(w, 201, teamView(nu))
}

type updateUserReq struct {
	Name     *string      `json:"name"`
	Role     *domain.Role `json:"role"`
	Active   *bool        `json:"active"`
	Password *string      `json:"password"` // reset: kata sandi sementara baru
	PIN      *string      `json:"pin"`
}

// PATCH /v1/users/{id}: owner mengubah nama, peran, status, kata sandi, atau PIN.
func (s *Server) updateUser(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	if !requireOwner(w, c) {
		return
	}
	var in updateUserReq
	if !decode(w, r, &in) {
		return
	}
	var p store.UserPatch
	var err error
	if in.Name != nil {
		n, ok := validName(*in.Name)
		if !ok {
			writeErr(w, 422, "invalid", "nama wajib diisi (maks. 80 karakter)")
			return
		}
		p.Name = &n
	}
	if in.Role != nil {
		if !in.Role.Valid() {
			writeErr(w, 422, "invalid", "peran harus owner, manager, atau cashier")
			return
		}
		p.Role = in.Role
	}
	if in.Active != nil {
		d := !*in.Active
		p.Disabled = &d
	}
	if in.Password != nil {
		if !validPassword(*in.Password) {
			writeErr(w, 422, "invalid", "kata sandi sementara minimal 8 karakter")
			return
		}
		h, err := auth.Hash(*in.Password)
		if err != nil {
			s.storeErr(w, r, err)
			return
		}
		p.PasswordHash = &h
	}
	if in.PIN != nil {
		if !pinRe.MatchString(*in.PIN) {
			writeErr(w, 422, "invalid", "PIN harus 4-6 angka")
			return
		}
		h, err := auth.Hash(*in.PIN)
		if err != nil {
			s.storeErr(w, r, err)
			return
		}
		p.PinHash = &h
	}
	if p == (store.UserPatch{}) {
		writeErr(w, 422, "invalid", "tidak ada perubahan")
		return
	}
	id := r.PathValue("id")
	nu, err := s.Store.UpdateUser(r.Context(), c.Tenant, c.Sub, id, p)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	// Menonaktifkan atau mereset kata sandi mencabut semua sesi akun itu. Token akses
	// yang masih berlaku ikut mati karena authed memeriksa akun di setiap permintaan.
	if nu.Disabled || p.PasswordHash != nil {
		if err := s.Store.RevokeUserRefresh(r.Context(), id); err != nil {
			s.storeErr(w, r, err)
			return
		}
	}
	writeJSON(w, 200, teamView(nu))
}

type changePasswordReq struct {
	Current string `json:"current_password"`
	New     string `json:"new_password"`
}

// POST /v1/me/password: pengguna mengganti kata sandinya sendiri. Semua sesi lama
// dicabut dan sesi baru langsung dikembalikan agar perangkat ini tetap masuk.
func (s *Server) changePassword(w http.ResponseWriter, r *http.Request, c auth.Claims) {
	var in changePasswordReq
	if !decode(w, r, &in) {
		return
	}
	if !s.limiter.allow("pw|"+c.Sub, s.Now()) {
		writeErr(w, 429, "too_many_attempts", "terlalu banyak percobaan, coba lagi sebentar")
		return
	}
	u, err := s.Store.UserByID(r.Context(), c.Sub)
	if err != nil {
		writeErr(w, 401, "unauthorized", "sesi tidak valid")
		return
	}
	switch {
	case !auth.Verify(in.Current, u.PasswordHash):
		writeErr(w, 403, "bad_password", "kata sandi saat ini salah")
		return
	case !validPassword(in.New):
		writeErr(w, 422, "invalid", "kata sandi baru minimal 8 karakter")
		return
	case in.New == in.Current:
		writeErr(w, 422, "invalid", "kata sandi baru harus berbeda")
		return
	}
	h, err := auth.Hash(in.New)
	if err != nil {
		s.storeErr(w, r, err)
		return
	}
	if err := s.Store.ChangePassword(r.Context(), u.ID, h); err != nil {
		s.storeErr(w, r, err)
		return
	}
	if err := s.Store.RevokeUserRefresh(r.Context(), u.ID); err != nil {
		s.storeErr(w, r, err)
		return
	}
	u.PasswordHash, u.MustChangePassword = h, false
	s.issueSession(w, r, u)
}
