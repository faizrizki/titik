// Package domain berisi tipe dan aturan bisnis POS titik.
// Semua uang adalah int64 rupiah (tidak pernah float).
package domain

import (
	"crypto/rand"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"
)

type Role string

const (
	RoleOwner   Role = "owner"
	RoleManager Role = "manager"
	RoleCashier Role = "cashier"
)

func (r Role) Valid() bool { return r == RoleOwner || r == RoleManager || r == RoleCashier }

// CanManageCatalog: boleh membuat/mengubah produk.
func (r Role) CanManageCatalog() bool { return r == RoleOwner || r == RoleManager }

// CanApprove: boleh menyetujui void/retur.
func (r Role) CanApprove() bool { return r == RoleOwner || r == RoleManager }

type User struct {
	ID           string
	TenantID     string
	BranchID     string
	Name         string
	Email        string
	Role         Role
	PasswordHash string
	PinHash      string // kosong jika tidak punya PIN
	// Disabled: akun dinonaktifkan (tidak bisa masuk, sesi dicabut). Riwayatnya tetap ada.
	Disabled bool
	// MustChangePassword: kata sandi sementara dari owner; klien meminta penggantian.
	MustChangePassword bool
}

// Profile: identitas usaha dan cabang pemanggil (untuk header struk dan pajak).
type Profile struct {
	TenantID      string `json:"tenant_id"`
	BusinessName  string `json:"business_name"`
	TaxBps        int    `json:"tax_bps"` // basis poin: 1100 = 11%
	BranchID      string `json:"branch_id"`
	BranchName    string `json:"branch_name"`
	BranchAddress string `json:"branch_address"`
}

type Product struct {
	ID       string `json:"id"`
	SKU      string `json:"sku"`
	Name     string `json:"name"`
	Category string `json:"category"`
	Price    int64  `json:"price"`
	Active   bool   `json:"active"`
	Rev      int64  `json:"rev"`
}

type PayMethod string

const (
	Cash PayMethod = "cash"
	QRIS PayMethod = "qris"
)

type TxnStatus string

const (
	StatusPaid     TxnStatus = "paid"
	StatusVoided   TxnStatus = "voided"
	StatusReturned TxnStatus = "returned"
)

type SaleLine struct {
	ProductID string `json:"product_id"`
	Qty       int    `json:"qty"`
	UnitPrice int64  `json:"unit_price"`
	// LineDiscount: diskon item (rupiah, untuk seluruh qty baris). Sudah termasuk
	// di dalam Sale.Discount; dipisah agar retur bisa dihitung per baris.
	LineDiscount int64 `json:"line_discount"`
	// Name hanya diisi pada respons baca (nama produk saat ini); diabaikan saat push.
	Name string `json:"name,omitempty"`
}

// Net = nilai baris setelah diskon item.
func (l SaleLine) Net() int64 { return int64(l.Qty)*l.UnitPrice - l.LineDiscount }

// Sale adalah transaksi yang dibuat di perangkat (offline) lalu dikirim lewat sync.
type Sale struct {
	ID        string     `json:"id"` // UUID dari klien: kunci idempotensi
	ShiftID   string     `json:"shift_id"`
	Number    string     `json:"number"` // mis. TRX-0187
	Method    PayMethod  `json:"method"`
	Discount  int64      `json:"discount"` // total semua diskon (item + transaksi)
	Tax       int64      `json:"tax"`      // pajak dalam rupiah, dihitung klien
	Paid      int64      `json:"paid"`
	CreatedAt time.Time  `json:"created_at"`
	Lines     []SaleLine `json:"lines"`
}

func (s Sale) Subtotal() int64 {
	var t int64
	for _, l := range s.Lines {
		t += int64(l.Qty) * l.UnitPrice
	}
	return t
}

func (s Sale) Total() int64 { return s.Subtotal() - s.Discount + s.Tax }

func (s Sale) Change() int64 {
	if s.Method != Cash {
		return 0
	}
	return s.Paid - s.Total()
}

// StockMovement: satu baris riwayat stok sebuah cabang. Delta positif menambah.
type StockMovement struct {
	ID        string    `json:"id"`
	ProductID string    `json:"product_id"`
	Delta     int       `json:"delta"`
	Reason    string    `json:"reason"` // opening|sale|return|void|adjustment
	RefID     string    `json:"ref_id,omitempty"`
	Note      string    `json:"note,omitempty"`
	By        string    `json:"by,omitempty"` // nama pelaku (penyesuaian manual)
	CreatedAt time.Time `json:"created_at"`
}

// AuditEntry: satu baris audit log tenant (retur disetujui, stok disesuaikan, dst).
type AuditEntry struct {
	ID        string         `json:"id"`
	Actor     string         `json:"actor"`  // nama pelaku
	Action    string         `json:"action"` // return.approve | stock.adjust
	Entity    string         `json:"entity"`
	EntityID  string         `json:"entity_id"`
	Meta      map[string]any `json:"meta"`
	CreatedAt time.Time      `json:"created_at"`
}

var ErrInvalid = errors.New("invalid")

func invalid(format string, a ...any) error {
	return fmt.Errorf("%w: %s", ErrInvalid, fmt.Sprintf(format, a...))
}

var uuidRe = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func IsUUID(s string) bool { return uuidRe.MatchString(strings.ToLower(s)) }

// NewUUID membuat UUID v4.
func NewUUID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func (s Sale) Validate() error {
	if !IsUUID(s.ID) {
		return invalid("id harus UUID")
	}
	if !IsUUID(s.ShiftID) {
		return invalid("shift_id harus UUID")
	}
	if len(s.Lines) == 0 {
		return invalid("transaksi tanpa item")
	}
	if s.Method != Cash && s.Method != QRIS {
		return invalid("metode pembayaran tidak dikenal: %q", s.Method)
	}
	var lineDisc int64
	for i, l := range s.Lines {
		if !IsUUID(l.ProductID) {
			return invalid("lines[%d].product_id harus UUID", i)
		}
		if l.Qty <= 0 {
			return invalid("lines[%d].qty harus > 0", i)
		}
		if l.UnitPrice < 0 {
			return invalid("lines[%d].unit_price tidak boleh negatif", i)
		}
		if l.LineDiscount < 0 || l.LineDiscount > int64(l.Qty)*l.UnitPrice {
			return invalid("lines[%d].line_discount di luar rentang 0..nilai baris", i)
		}
		lineDisc += l.LineDiscount
	}
	if s.Discount < 0 || s.Discount > s.Subtotal() {
		return invalid("diskon di luar rentang 0..subtotal")
	}
	if lineDisc > s.Discount {
		return invalid("jumlah diskon item melebihi total diskon")
	}
	if s.Tax < 0 {
		return invalid("pajak tidak boleh negatif")
	}
	// Batas wajar tanpa mengetahui tarif tenant: pajak tidak melebihi dasar pengenaan (tarif 100%).
	if s.Tax > s.Subtotal()-s.Discount {
		return invalid("pajak (%d) melebihi nilai transaksi setelah diskon (%d)", s.Tax, s.Subtotal()-s.Discount)
	}
	if s.Method == Cash && s.Paid < s.Total() {
		return invalid("uang diterima (%d) kurang dari total (%d)", s.Paid, s.Total())
	}
	return nil
}

type ShiftOpen struct {
	ID          string    `json:"id"`
	OpeningCash int64     `json:"opening_cash"`
	OpenedAt    time.Time `json:"opened_at"`
}

func (s ShiftOpen) Validate() error {
	if !IsUUID(s.ID) {
		return invalid("id harus UUID")
	}
	if s.OpeningCash < 0 {
		return invalid("kas awal tidak boleh negatif")
	}
	return nil
}

type ShiftClose struct {
	ID          string    `json:"id"`
	ClosingCash int64     `json:"closing_cash"`
	ClosedAt    time.Time `json:"closed_at"`
}

func (s ShiftClose) Validate() error {
	if !IsUUID(s.ID) {
		return invalid("id harus UUID")
	}
	if s.ClosingCash < 0 {
		return invalid("kas akhir tidak boleh negatif")
	}
	return nil
}

type Transaction struct {
	Sale
	BranchID   string    `json:"branch_id"`
	UserID     string    `json:"user_id"`
	Status     TxnStatus `json:"status"`
	Refunded   int64     `json:"refunded"`
	ReceivedAt time.Time `json:"received_at"`
	// Rev: kursor delta pull; naik saat transaksi dibuat atau berubah (void/retur).
	Rev int64 `json:"rev"`
	// CashierName: nama pembuat transaksi (untuk dasbor di perangkat lain).
	CashierName string `json:"cashier_name,omitempty"`
	// Returns: riwayat void/retur (hanya pada respons mode delta), agar laporan di
	// perangkat lain bisa menghitung pengembalian per tanggal retur.
	Returns []ReturnInfo `json:"returns,omitempty"`
	// ReturnedQty: jumlah yang sudah diretur per produk (hanya pada detail transaksi).
	ReturnedQty map[string]int `json:"returned_qty,omitempty"`
}

type ReturnKind string

const (
	ReturnVoid    ReturnKind = "void"
	ReturnPartial ReturnKind = "partial"
)

type ReturnItem struct {
	ProductID string `json:"product_id"`
	Qty       int    `json:"qty"`
}

// ReturnInfo: ringkasan satu void/retur untuk dibaca klien.
type ReturnInfo struct {
	ID        string       `json:"id"`
	Kind      ReturnKind   `json:"kind"`
	Amount    int64        `json:"amount"`
	Reason    string       `json:"reason"`
	CreatedAt time.Time    `json:"created_at"`
	Items     []ReturnItem `json:"items"`
}

type Return struct {
	ID            string
	TransactionID string
	Kind          ReturnKind
	Items         []ReturnItem
	Reason        string
	Amount        int64
	RequestedBy   string
	ApprovedBy    string
}

// roundDiv: pembagian bilangan bulat dengan pembulatan half-up (n >= 0, d > 0).
// Harus identik dengan roundDiv di aplikasi (lib/core/pricing.dart).
// ExpectedTax: pajak yang benar untuk dasar pengenaan [base] pada tarif [bps], dengan
// rumus yang sama persis dengan aplikasi (half-up).
func ExpectedTax(base int64, bps int) int64 {
	if bps <= 0 || base <= 0 {
		return 0
	}
	return roundDiv(base*int64(bps), 10000)
}

// ValidateTax: pajak harus sama dengan tarif tenant (bukan sekadar di bawah batas atas).
func (s Sale) ValidateTax(bps int) error {
	if want := ExpectedTax(s.Subtotal()-s.Discount, bps); s.Tax != want {
		return invalid("pajak %d tidak sesuai tarif tenant (seharusnya %d)", s.Tax, want)
	}
	return nil
}

func roundDiv(n, d int64) int64 { return (n*2 + d) / (d * 2) }

// PlanReturn menghitung nilai retur dari transaksi asli (server yang menghitung,
// bukan klien) dan memvalidasi jumlah. Rumusnya sama dengan aplikasi
// (refundAmount di pricing.dart): nilai kumulatif yang dikembalikan sebanding
// dengan nilai bersih (setelah diskon item) barang yang sudah diretur terhadap
// total transaksi (termasuk diskon transaksi dan pajak); retur terakhir
// menghabiskan sisa persis sehingga tidak ada selisih pembulatan.
func PlanReturn(t Transaction, kind ReturnKind, items []ReturnItem) ([]ReturnItem, int64, error) {
	if t.Status == StatusVoided {
		return nil, 0, invalid("transaksi sudah di-void")
	}
	type agg struct {
		qty int
		net int64
	}
	by := map[string]*agg{}
	var order []string
	var netAll int64
	for _, l := range t.Lines {
		a := by[l.ProductID]
		if a == nil {
			a = &agg{}
			by[l.ProductID] = a
			order = append(order, l.ProductID)
		}
		a.qty += l.Qty
		a.net += l.Net()
		netAll += l.Net()
	}
	remaining := func(pid string) int { return by[pid].qty - t.ReturnedQty[pid] }

	switch kind {
	case ReturnVoid:
		if t.Refunded > 0 {
			return nil, 0, invalid("transaksi sudah punya retur; gunakan retur sebagian")
		}
		out := make([]ReturnItem, 0, len(order))
		for _, pid := range order {
			if q := remaining(pid); q > 0 {
				out = append(out, ReturnItem{ProductID: pid, Qty: q})
			}
		}
		if amount := t.Total() - t.Refunded; amount > 0 && len(out) > 0 {
			return out, amount, nil
		}
		return nil, 0, invalid("tidak ada nilai yang dapat di-void")
	case ReturnPartial:
	default:
		return nil, 0, invalid("kind harus void atau partial")
	}

	if len(items) == 0 {
		return nil, 0, invalid("pilih minimal satu item")
	}
	req := map[string]int{}
	for _, it := range items {
		if _, ok := by[it.ProductID]; !ok {
			return nil, 0, invalid("produk %s tidak ada di transaksi", it.ProductID)
		}
		if it.Qty <= 0 {
			return nil, 0, invalid("qty retur harus > 0")
		}
		req[it.ProductID] += it.Qty
	}
	for pid, q := range req {
		if max := remaining(pid); q > max {
			return nil, 0, invalid("qty retur %d di luar 1..%d", q, max)
		}
	}
	if netAll <= 0 {
		return nil, 0, invalid("transaksi tanpa nilai tidak bisa diretur")
	}
	var returnedNet int64
	all := true
	out := make([]ReturnItem, 0, len(req))
	for _, pid := range order {
		a := by[pid]
		q := t.ReturnedQty[pid] + req[pid]
		if q == a.qty {
			returnedNet += a.net
		} else {
			returnedNet += roundDiv(a.net*int64(q), int64(a.qty))
			all = false
		}
		if req[pid] > 0 {
			out = append(out, ReturnItem{ProductID: pid, Qty: req[pid]})
		}
	}
	cumulative := t.Total()
	if !all {
		cumulative = roundDiv(t.Total()*returnedNet, netAll)
	}
	amount := cumulative - t.Refunded
	if amount <= 0 {
		return nil, 0, invalid("nilai retur tidak valid")
	}
	if t.Refunded+amount > t.Total() {
		return nil, 0, invalid("total retur melebihi nilai transaksi")
	}
	return out, amount, nil
}
