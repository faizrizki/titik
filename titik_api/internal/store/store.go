// Package store mendefinisikan akses data. Implementasi: store/pg (produksi) dan store/mem (dev & test).
package store

import (
	"context"
	"errors"
	"time"

	"github.com/titik-pos/titik-api/internal/domain"
)

var (
	ErrNotFound     = errors.New("tidak ditemukan")
	ErrConflict     = errors.New("konflik data")
	ErrShiftMissing = errors.New("shift belum dikenal server")
	// ErrRefreshReused: refresh token yang sudah dicabut dipakai lagi (indikasi pencurian).
	ErrRefreshReused = errors.New("refresh token dipakai ulang")
)

// Scope identitas pemanggil. Setiap query WAJIB dibatasi TenantID.
type Scope struct {
	TenantID string
	BranchID string
	UserID   string
}

type Store interface {
	Ping(ctx context.Context) error

	UserByEmail(ctx context.Context, email string) (domain.User, error)
	UserByID(ctx context.Context, id string) (domain.User, error)

	// Refresh token (hanya hash). UseRefresh mencabut token (rotasi) dan mengembalikan
	// pemiliknya; ErrNotFound bila tak dikenal/kedaluwarsa, ErrRefreshReused (beserta
	// userID) bila sudah dicabut sebelumnya.
	SaveRefresh(ctx context.Context, userID, tokenHash string, expires time.Time) error
	UseRefresh(ctx context.Context, tokenHash string, now time.Time) (userID string, err error)
	RevokeRefresh(ctx context.Context, tokenHash string) error
	RevokeUserRefresh(ctx context.Context, userID string) error

	// Tim: pengelolaan akun oleh owner. Semua perubahan tercatat di audit log dalam
	// transaksi yang sama. ListUsers menyertakan akun nonaktif, urut nama.
	ListUsers(ctx context.Context, tenantID string) ([]domain.User, error)
	// CreateUser: ErrConflict bila email sudah dipakai (unik lintas tenant).
	CreateUser(ctx context.Context, actorID string, u domain.User) (domain.User, error)
	// UpdateUser: ErrNotFound bila bukan milik tenant. Aturan yang dijaga di sini agar
	// atomik: akun sendiri tidak boleh dinonaktifkan atau diubah perannya, dan tenant
	// harus tetap punya minimal satu owner aktif (ErrInvalid).
	UpdateUser(ctx context.Context, tenantID, actorID, id string, p UserPatch) (domain.User, error)
	// ChangePassword mengganti hash kata sandi sendiri dan menghapus tanda wajib ganti.
	ChangePassword(ctx context.Context, userID, hash string) error

	// Managers mengembalikan user yang boleh menyetujui (owner/manager) di tenant.
	Managers(ctx context.Context, tenantID string) ([]domain.User, error)

	// Profile: nama usaha, pajak, dan cabang. ErrNotFound bila tidak ada.
	Profile(ctx context.Context, tenantID, branchID string) (domain.Profile, error)

	// Produk (cursor = rev). Mengembalikan rev tertinggi yang terlihat.
	ListProducts(ctx context.Context, tenantID string, sinceRev int64) ([]domain.Product, int64, error)
	CreateProduct(ctx context.Context, sc Scope, p domain.Product, initialStock int) (domain.Product, error)
	UpdateProduct(ctx context.Context, tenantID, id string, patch ProductPatch) (domain.Product, error)
	// StockLevels = SUM(stock_movements) per produk untuk cabang.
	StockLevels(ctx context.Context, tenantID, branchID string) (map[string]int, error)

	// AdjustStock menambah/mengurangi stok cabang secara manual (delta <> 0) dan
	// mencatat alasan serta pelakunya. Saldo tidak boleh jadi negatif (ErrInvalid).
	// ErrNotFound bila produk bukan milik tenant. Mengembalikan saldo baru.
	AdjustStock(ctx context.Context, sc Scope, productID string, delta int, note string) (balance int, err error)
	// StockMovements: riwayat stok cabang, terbaru dulu. productID kosong = semua produk.
	StockMovements(ctx context.Context, sc Scope, productID string, limit int) ([]domain.StockMovement, error)

	// AuditLog: catatan audit tenant, terbaru dulu.
	AuditLog(ctx context.Context, tenantID string, limit int) ([]domain.AuditEntry, error)

	// Operasi sinkron. Idempoten per opID: pemanggilan ulang mengembalikan dup=true tanpa efek.
	ApplySale(ctx context.Context, sc Scope, opID string, s domain.Sale) (dup bool, err error)
	ApplyShiftOpen(ctx context.Context, sc Scope, opID string, s domain.ShiftOpen) (dup bool, err error)
	ApplyShiftClose(ctx context.Context, sc Scope, opID string, s domain.ShiftClose) (dup bool, err error)

	ListTransactions(ctx context.Context, sc Scope, limit int) ([]domain.Transaction, error)
	// TransactionChanges: transaksi cabang yang dibuat/berubah setelah sinceRev, urut
	// rev naik (delta pull). rev = kursor berikutnya; more = masih ada halaman lagi.
	TransactionChanges(ctx context.Context, sc Scope, sinceRev int64, limit int) (items []domain.Transaction, rev int64, more bool, err error)
	GetTransaction(ctx context.Context, tenantID, id string) (domain.Transaction, error)
	// CreateReturn memproses retur secara atomik. build dipanggil di DALAM kunci
	// transaksi dengan data terbaru (agar dua retur serentak tidak menghitung dari
	// data basi). Retur dengan retID yang sudah pernah diproses mengembalikan hasil
	// sebelumnya tanpa efek baru; retID milik transaksi lain = ErrConflict.
	CreateReturn(ctx context.Context, sc Scope, txnID, retID string,
		build func(domain.Transaction) (domain.Return, error)) (domain.Return, error)
}

// ProductPatch: nil berarti tidak diubah.
type ProductPatch struct {
	Name     *string
	Category *string
	Price    *int64
	Active   *bool
}

// UserPatch: perubahan akun oleh owner; field nil = tidak diubah.
// PasswordHash mengatur ulang kata sandi sekaligus mewajibkan penggantian saat masuk.
type UserPatch struct {
	Name         *string
	Role         *domain.Role
	Disabled     *bool
	PasswordHash *string
	PinHash      *string
}
