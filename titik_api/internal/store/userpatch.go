package store

import (
	"fmt"

	"github.com/titik-pos/titik-api/internal/domain"
)

// UserEvent: satu entri audit yang dihasilkan perubahan akun.
type UserEvent struct {
	Action string
	Meta   map[string]any
}

// ApplyUserPatch menerapkan [UserPatch] ke [domain.User] dan menjaga aturan tim.
// Dipakai bersama oleh store mem dan pg agar perilakunya identik.
// otherActiveOwners = jumlah owner aktif lain di tenant (tanpa akun ini).
func ApplyUserPatch(actorID string, u domain.User, p UserPatch, otherActiveOwners int) (domain.User, []UserEvent, error) {
	bad := func(f string, a ...any) error { return fmt.Errorf("%w: %s", domain.ErrInvalid, fmt.Sprintf(f, a...)) }
	self := u.ID == actorID
	var ev []UserEvent
	base := func(extra map[string]any) map[string]any {
		m := map[string]any{"name": u.Name, "email": u.Email}
		for k, v := range extra {
			m[k] = v
		}
		return m
	}

	if p.Role != nil && *p.Role != u.Role {
		if !p.Role.Valid() {
			return u, nil, bad("peran tidak dikenal")
		}
		if self {
			return u, nil, bad("tidak boleh mengubah peran akun sendiri")
		}
		if u.Role == domain.RoleOwner && !u.Disabled && otherActiveOwners < 1 {
			return u, nil, bad("tenant harus punya minimal satu owner aktif")
		}
		ev = append(ev, UserEvent{"user.role", base(map[string]any{"from": string(u.Role), "to": string(*p.Role)})})
		u.Role = *p.Role
	}
	if p.Disabled != nil && *p.Disabled != u.Disabled {
		if *p.Disabled {
			if self {
				return u, nil, bad("tidak boleh menonaktifkan akun sendiri")
			}
			if u.Role == domain.RoleOwner && otherActiveOwners < 1 {
				return u, nil, bad("tenant harus punya minimal satu owner aktif")
			}
			ev = append(ev, UserEvent{"user.deactivate", base(nil)})
		} else {
			ev = append(ev, UserEvent{"user.activate", base(nil)})
		}
		u.Disabled = *p.Disabled
	}
	if p.Name != nil && *p.Name != u.Name {
		u.Name = *p.Name
	}
	if p.PasswordHash != nil {
		u.PasswordHash = *p.PasswordHash
		u.MustChangePassword = true
		ev = append(ev, UserEvent{"user.reset_password", base(nil)})
	}
	if p.PinHash != nil {
		u.PinHash = *p.PinHash
		ev = append(ev, UserEvent{"user.set_pin", base(nil)})
	}
	return u, ev, nil
}
