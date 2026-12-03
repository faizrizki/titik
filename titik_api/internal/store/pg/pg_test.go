package pg_test

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
	"github.com/titik-pos/titik-api/internal/store/pg"
)

// Test integrasi: jalan hanya jika TEST_DATABASE_URL di-set (CI memakai service postgres).
func TestSyncIdempotencyOnPostgres(t *testing.T) {
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL tidak di-set")
	}
	ctx := context.Background()
	s, err := pg.Open(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if err := s.Migrate(ctx); err != nil {
		t.Fatal(err)
	}
	if err := s.Seed(ctx); err != nil {
		t.Fatal(err)
	}
	u, err := s.UserByEmail(ctx, "sari@kopisudut.id")
	if err != nil {
		t.Fatal(err)
	}
	sc := store.Scope{TenantID: u.TenantID, BranchID: u.BranchID, UserID: u.ID}
	prods, _, err := s.ListProducts(ctx, u.TenantID, 0)
	if err != nil || len(prods) == 0 {
		t.Fatalf("produk: %v %v", len(prods), err)
	}
	p := prods[0]
	before, _ := s.StockLevels(ctx, u.TenantID, u.BranchID)

	shift := domain.ShiftOpen{ID: domain.NewUUID(), OpeningCash: 100000, OpenedAt: time.Now()}
	if dup, err := s.ApplyShiftOpen(ctx, sc, domain.NewUUID(), shift); dup || err != nil {
		t.Fatalf("shift open: dup=%v err=%v", dup, err)
	}
	sale := domain.Sale{ID: domain.NewUUID(), ShiftID: shift.ID, Number: "TRX-T1", Method: domain.Cash,
		Paid: p.Price * 2, CreatedAt: time.Now(),
		Lines: []domain.SaleLine{{ProductID: p.ID, Qty: 2, UnitPrice: p.Price}}}
	op := domain.NewUUID()
	if dup, err := s.ApplySale(ctx, sc, op, sale); dup || err != nil {
		t.Fatalf("sale: dup=%v err=%v", dup, err)
	}
	if dup, err := s.ApplySale(ctx, sc, op, sale); !dup || err != nil {
		t.Fatalf("kirim ulang harus dup: dup=%v err=%v", dup, err)
	}
	after, _ := s.StockLevels(ctx, u.TenantID, u.BranchID)
	if after[p.ID] != before[p.ID]-2 {
		t.Fatalf("stok harus turun 2 sekali: %d -> %d", before[p.ID], after[p.ID])
	}
	// shift tak dikenal
	bad := sale
	bad.ID, bad.ShiftID = domain.NewUUID(), domain.NewUUID()
	if _, err := s.ApplySale(ctx, sc, domain.NewUUID(), bad); err != store.ErrShiftMissing {
		t.Fatalf("harus ErrShiftMissing, dapat %v", err)
	}
}

func openTestDB(t *testing.T) (*pg.Store, domain.User) {
	t.Helper()
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("TEST_DATABASE_URL tidak di-set")
	}
	ctx := context.Background()
	s, err := pg.Open(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	if err := s.Migrate(ctx); err != nil {
		t.Fatal(err)
	}
	if err := s.Seed(ctx); err != nil {
		t.Fatal(err)
	}
	u, err := s.UserByEmail(ctx, "sari@kopisudut.id")
	if err != nil {
		t.Fatal(err)
	}
	return s, u
}

func TestProfileOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	p, err := s.Profile(ctx, u.TenantID, u.BranchID)
	if err != nil {
		t.Fatal(err)
	}
	if p.BusinessName != "Kopi Sudut" || p.BranchName != "Sudut Dipatiukur" || p.TaxBps != 0 {
		t.Fatalf("profil salah: %+v", p)
	}
	// cabang milik tenant lain tidak boleh terbaca
	if _, err := s.Profile(ctx, u.TenantID, domain.NewUUID()); err != store.ErrNotFound {
		t.Fatalf("cabang asing harus ErrNotFound, dapat %v", err)
	}
	if _, err := s.Profile(ctx, domain.NewUUID(), u.BranchID); err != store.ErrNotFound {
		t.Fatalf("tenant asing harus ErrNotFound, dapat %v", err)
	}
}

func TestUserByIDOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	got, err := s.UserByID(context.Background(), u.ID)
	if err != nil || got.Email != u.Email || got.Role != u.Role {
		t.Fatalf("UserByID: %+v %v", got, err)
	}
	if _, err := s.UserByID(context.Background(), domain.NewUUID()); err != store.ErrNotFound {
		t.Fatalf("user tak dikenal harus ErrNotFound, dapat %v", err)
	}
}

func TestRefreshTokensOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	now := time.Now()
	h := func() string { return "h-" + domain.NewUUID() }

	// rotasi: pakai sekali berhasil, kedua kali = dipakai ulang (beserta pemilik)
	a := h()
	if err := s.SaveRefresh(ctx, u.ID, a, now.Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	if uid, err := s.UseRefresh(ctx, a, now); err != nil || uid != u.ID {
		t.Fatalf("pakai pertama: %q %v", uid, err)
	}
	if uid, err := s.UseRefresh(ctx, a, now); err != store.ErrRefreshReused || uid != u.ID {
		t.Fatalf("pakai kedua harus ErrRefreshReused beserta pemilik: %q %v", uid, err)
	}

	// tak dikenal & kedaluwarsa
	if _, err := s.UseRefresh(ctx, h(), now); err != store.ErrNotFound {
		t.Fatalf("tak dikenal: %v", err)
	}
	exp := h()
	if err := s.SaveRefresh(ctx, u.ID, exp, now.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	if _, err := s.UseRefresh(ctx, exp, now); err != store.ErrNotFound {
		t.Fatalf("kedaluwarsa harus ErrNotFound, dapat %v", err)
	}

	// logout mencabut; sesudahnya dianggap dipakai ulang
	b := h()
	_ = s.SaveRefresh(ctx, u.ID, b, now.Add(time.Hour))
	if err := s.RevokeRefresh(ctx, b); err != nil {
		t.Fatal(err)
	}
	if _, err := s.UseRefresh(ctx, b, now); err != store.ErrRefreshReused {
		t.Fatalf("setelah dicabut: %v", err)
	}

	// cabut semua sesi pengguna
	c1, c2 := h(), h()
	_ = s.SaveRefresh(ctx, u.ID, c1, now.Add(time.Hour))
	_ = s.SaveRefresh(ctx, u.ID, c2, now.Add(time.Hour))
	if err := s.RevokeUserRefresh(ctx, u.ID); err != nil {
		t.Fatal(err)
	}
	for _, x := range []string{c1, c2} {
		if _, err := s.UseRefresh(ctx, x, now); err != store.ErrRefreshReused {
			t.Fatalf("semua sesi harus tercabut: %v", err)
		}
	}
}

// Dua permintaan serentak dengan token yang sama: tepat satu yang menang.
func TestRefreshConcurrentUseOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	tok := "h-" + domain.NewUUID()
	if err := s.SaveRefresh(ctx, u.ID, tok, time.Now().Add(time.Hour)); err != nil {
		t.Fatal(err)
	}
	const n = 8
	res := make(chan error, n)
	for i := 0; i < n; i++ {
		go func() { _, err := s.UseRefresh(ctx, tok, time.Now()); res <- err }()
	}
	wins, reused := 0, 0
	for i := 0; i < n; i++ {
		switch err := <-res; err {
		case nil:
			wins++
		case store.ErrRefreshReused:
			reused++
		default:
			t.Fatalf("galat tak terduga: %v", err)
		}
	}
	if wins != 1 || reused != n-1 {
		t.Fatalf("harus tepat 1 pemenang: menang=%d dipakai-ulang=%d", wins, reused)
	}
}

// setupSale: shift + transaksi (2 produk berbeda; diskon item, diskon transaksi, pajak).
func setupSale(t *testing.T, s *pg.Store, u domain.User, qtyA, qtyB int) (domain.Sale, domain.Product, domain.Product, store.Scope) {
	t.Helper()
	ctx := context.Background()
	prods, _, err := s.ListProducts(ctx, u.TenantID, 0)
	if err != nil || len(prods) < 2 {
		t.Fatalf("produk: %d %v", len(prods), err)
	}
	a, b := prods[0], prods[1]
	sc := store.Scope{TenantID: u.TenantID, BranchID: u.BranchID, UserID: u.ID}
	shift := domain.ShiftOpen{ID: domain.NewUUID(), OpeningCash: 0, OpenedAt: time.Now()}
	if _, err := s.ApplyShiftOpen(ctx, sc, domain.NewUUID(), shift); err != nil {
		t.Fatal(err)
	}
	sale := domain.Sale{
		ID: domain.NewUUID(), ShiftID: shift.ID, Number: "TRX-R", Method: domain.Cash, CreatedAt: time.Now(),
		Lines: []domain.SaleLine{
			{ProductID: a.ID, Qty: qtyA, UnitPrice: a.Price, LineDiscount: a.Price / 10},
			{ProductID: b.ID, Qty: qtyB, UnitPrice: b.Price},
		},
	}
	sale.Discount = a.Price/10 + 1000 // diskon item + diskon transaksi Rp1.000
	sale.Tax = 1234
	sale.Paid = sale.Total() + 5000
	if err := sale.Validate(); err != nil {
		t.Fatal(err)
	}
	if dup, err := s.ApplySale(ctx, sc, domain.NewUUID(), sale); dup || err != nil {
		t.Fatalf("sale: %v %v", dup, err)
	}
	return sale, a, b, sc
}

func planner(retID string, kind domain.ReturnKind, items []domain.ReturnItem, amountOut *int64) func(domain.Transaction) (domain.Return, error) {
	return func(tx domain.Transaction) (domain.Return, error) {
		its, amt, err := domain.PlanReturn(tx, kind, items)
		if err != nil {
			return domain.Return{}, err
		}
		if amountOut != nil {
			*amountOut = amt
		}
		return domain.Return{ID: retID, TransactionID: tx.ID, Kind: kind, Items: its, Reason: "uji",
			Amount: amt, RequestedBy: tx.UserID, ApprovedBy: tx.UserID}, nil
	}
}

func TestReturnProportionalIdempotentOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	sale, a, b, sc := setupSale(t, s, u, 2, 1)

	// Pajak dan diskon item tersimpan dan terbaca kembali.
	got, err := s.GetTransaction(ctx, u.TenantID, sale.ID)
	if err != nil || got.Tax != sale.Tax || got.Total() != sale.Total() || got.Lines[0].LineDiscount != sale.Lines[0].LineDiscount {
		t.Fatalf("transaksi tidak utuh: %+v err=%v", got, err)
	}

	// Acuan: PlanReturn pada data di memori; hasil lewat database harus sama.
	mem := domain.Transaction{Sale: sale, Status: domain.StatusPaid, ReturnedQty: map[string]int{}}
	stockBefore, _ := s.StockLevels(ctx, u.TenantID, u.BranchID)

	steps := []struct {
		pid string
		id  string
	}{{a.ID, domain.NewUUID()}, {b.ID, domain.NewUUID()}, {a.ID, domain.NewUUID()}}
	var sum int64
	for i, st := range steps {
		items := []domain.ReturnItem{{ProductID: st.pid, Qty: 1}}
		_, want, err := domain.PlanReturn(mem, domain.ReturnPartial, items)
		if err != nil {
			t.Fatal(err)
		}
		var amt int64
		r, err := s.CreateReturn(ctx, sc, sale.ID, st.id, planner(st.id, domain.ReturnPartial, items, &amt))
		if err != nil || r.Amount != want || amt != want {
			t.Fatalf("langkah %d: db=%d acuan=%d err=%v", i+1, r.Amount, want, err)
		}
		mem.Refunded += want
		mem.ReturnedQty[st.pid]++
		sum += want

		if i == 0 { // kirim ulang id yang sama: hasil sama, tanpa efek baru
			again, err := s.CreateReturn(ctx, sc, sale.ID, st.id, func(domain.Transaction) (domain.Return, error) {
				t.Fatal("build tidak boleh dipanggil untuk id yang sudah diproses")
				return domain.Return{}, nil
			})
			if err != nil || again.Amount != r.Amount {
				t.Fatalf("kirim ulang: %+v %v", again, err)
			}
		}
	}
	if sum != sale.Total() {
		t.Fatalf("retur kumulatif %d harus = total %d", sum, sale.Total())
	}
	after, _ := s.StockLevels(ctx, u.TenantID, u.BranchID)
	if after[a.ID] != stockBefore[a.ID]+2 || after[b.ID] != stockBefore[b.ID]+1 {
		t.Fatalf("stok kembali tepat sekali per unit: a %d->%d b %d->%d",
			stockBefore[a.ID], after[a.ID], stockBefore[b.ID], after[b.ID])
	}
	// semua sudah diretur
	id := domain.NewUUID()
	if _, err := s.CreateReturn(ctx, sc, sale.ID, id,
		planner(id, domain.ReturnPartial, []domain.ReturnItem{{ProductID: a.ID, Qty: 1}}, nil)); err == nil {
		t.Fatal("retur melebihi sisa harus ditolak")
	}
	// id retur milik transaksi lain = konflik
	other, _, _, _ := setupSale(t, s, u, 1, 1)
	if _, err := s.CreateReturn(ctx, sc, other.ID, steps[0].id, planner(steps[0].id, domain.ReturnPartial,
		[]domain.ReturnItem{{ProductID: a.ID, Qty: 1}}, nil)); err != store.ErrConflict {
		t.Fatalf("id retur transaksi lain harus ErrConflict, dapat %v", err)
	}
}

// Retur serentak: masing-masing menghitung dari data terbaru (dalam kunci transaksi),
// sehingga jumlahnya tepat total dan tidak ada yang melebihi sisa.
func TestReturnConcurrentOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	const qty = 4
	sale, a, _, sc := setupSale(t, s, u, qty, 1)

	const workers = qty + 3 // lebih banyak dari qty: kelebihan harus ditolak
	type res struct {
		amt int64
		err error
	}
	out := make(chan res, workers)
	for i := 0; i < workers; i++ {
		go func() {
			id := domain.NewUUID()
			r, err := s.CreateReturn(ctx, sc, sale.ID, id,
				planner(id, domain.ReturnPartial, []domain.ReturnItem{{ProductID: a.ID, Qty: 1}}, nil))
			out <- res{r.Amount, err}
		}()
	}
	ok, rejected := 0, 0
	var sumA int64
	for i := 0; i < workers; i++ {
		r := <-out
		switch {
		case r.err == nil:
			ok++
			sumA += r.amt
		case errors.Is(r.err, domain.ErrInvalid):
			rejected++
		default:
			t.Fatalf("galat tak terduga: %v", r.err)
		}
	}
	if ok != qty || rejected != workers-qty {
		t.Fatalf("harus tepat %d berhasil: berhasil=%d ditolak=%d", qty, ok, rejected)
	}
	got, _ := s.GetTransaction(ctx, u.TenantID, sale.ID)
	if got.ReturnedQty[a.ID] != qty || got.Refunded != sumA {
		t.Fatalf("keadaan akhir: returned=%d refunded=%d jumlah=%d", got.ReturnedQty[a.ID], got.Refunded, sumA)
	}
	// Jumlah semua retur produk A dari data kumulatif harus sama dengan acuan berurutan.
	mem := domain.Transaction{Sale: sale, Status: domain.StatusPaid, ReturnedQty: map[string]int{}}
	var want int64
	for i := 0; i < qty; i++ {
		_, amt, err := domain.PlanReturn(mem, domain.ReturnPartial, []domain.ReturnItem{{ProductID: a.ID, Qty: 1}})
		if err != nil {
			t.Fatal(err)
		}
		mem.Refunded += amt
		mem.ReturnedQty[a.ID]++
		want += amt
	}
	if sumA != want {
		t.Fatalf("jumlah serentak %d harus sama dengan berurutan %d", sumA, want)
	}
}

// Delta pull transaksi: rev naik saat transaksi dibuat dan saat status berubah
// (retur), urutannya benar, dan nama produk/kasir ikut terbaca.
func TestTransactionChangesOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	sc := store.Scope{TenantID: u.TenantID, BranchID: u.BranchID, UserID: u.ID}

	_, base, _, err := s.TransactionChanges(ctx, sc, 0, 1000)
	if err != nil {
		t.Fatal(err)
	}

	first, a, _, sc2 := setupSale(t, s, u, 2, 1)
	second, _, _, _ := setupSale(t, s, u, 1, 1)

	items, rev, more, err := s.TransactionChanges(ctx, sc, base, 50)
	if err != nil || more || len(items) != 2 {
		t.Fatalf("harus 2 transaksi baru: n=%d more=%v err=%v", len(items), more, err)
	}
	if items[0].ID != first.ID || items[1].ID != second.ID || items[0].Rev >= items[1].Rev || rev != items[1].Rev {
		t.Fatalf("urutan/rev salah: %v %v rev=%d", items[0].Rev, items[1].Rev, rev)
	}
	if items[0].CashierName == "" || len(items[0].Lines) == 0 || items[0].Lines[0].Name == "" {
		t.Fatalf("nama kasir/produk harus ikut: %+v", items[0])
	}

	// Tanpa perubahan: kosong, kursor tetap.
	none, rev2, _, _ := s.TransactionChanges(ctx, sc, rev, 50)
	if len(none) != 0 || rev2 != rev {
		t.Fatalf("harus kosong: %d rev=%d/%d", len(none), rev2, rev)
	}

	// Retur mengubah baris transaksi -> rev naik -> muncul lagi.
	id := domain.NewUUID()
	if _, err := s.CreateReturn(ctx, sc2, first.ID, id,
		planner(id, domain.ReturnPartial, []domain.ReturnItem{{ProductID: a.ID, Qty: 1}}, nil)); err != nil {
		t.Fatal(err)
	}
	ch, rev3, _, _ := s.TransactionChanges(ctx, sc, rev, 50)
	if len(ch) != 1 || ch[0].ID != first.ID || ch[0].Status != domain.StatusReturned || ch[0].Rev <= rev || rev3 != ch[0].Rev {
		t.Fatalf("retur harus muncul di delta: %+v", ch)
	}
	if len(ch[0].Returns) != 1 || ch[0].Returns[0].ID != id || ch[0].Returns[0].Kind != domain.ReturnPartial ||
		ch[0].Returns[0].CreatedAt.IsZero() || len(ch[0].Returns[0].Items) != 1 || ch[0].Returns[0].Items[0].ProductID != a.ID {
		t.Fatalf("riwayat retur salah: %+v", ch[0].Returns)
	}

	// Halaman: limit 1 menandai more.
	page, _, more, _ := s.TransactionChanges(ctx, sc, base, 1)
	if len(page) != 1 || !more {
		t.Fatalf("limit 1 harus more=true: n=%d more=%v", len(page), more)
	}
}

// Penyesuaian stok: saldo, riwayat dengan nama pelaku, tolak negatif, dan dua
// pengurangan serentak tidak boleh membuat saldo negatif.
func TestStockAdjustmentOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	sc := store.Scope{TenantID: u.TenantID, BranchID: u.BranchID, UserID: u.ID}
	p, err := s.CreateProduct(ctx, sc, domain.Product{SKU: "ADJ-" + domain.NewUUID()[:8], Name: "Uji stok", Price: 1000}, 5)
	if err != nil {
		t.Fatal(err)
	}

	bal, err := s.AdjustStock(ctx, sc, p.ID, 3, "restock")
	if err != nil || bal != 8 {
		t.Fatalf("saldo 8, dapat %d %v", bal, err)
	}
	if _, err := s.AdjustStock(ctx, sc, p.ID, -9, "salah"); !errors.Is(err, domain.ErrInvalid) {
		t.Fatalf("negatif harus ditolak: %v", err)
	}
	if _, err := s.AdjustStock(ctx, sc, domain.NewUUID(), 1, "x"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("produk tak dikenal: %v", err)
	}
	other := store.Scope{TenantID: domain.NewUUID(), BranchID: sc.BranchID, UserID: u.ID}
	if _, err := s.AdjustStock(ctx, other, p.ID, 1, "x"); !errors.Is(err, store.ErrNotFound) {
		t.Fatalf("tenant lain tidak boleh menyesuaikan: %v", err)
	}

	// 8 unit, 4 pengurangan serentak @3: paling banyak 2 yang boleh berhasil.
	done := make(chan error, 4)
	for i := 0; i < 4; i++ {
		go func() { _, err := s.AdjustStock(ctx, sc, p.ID, -3, "serentak"); done <- err }()
	}
	ok := 0
	for i := 0; i < 4; i++ {
		if err := <-done; err == nil {
			ok++
		} else if !errors.Is(err, domain.ErrInvalid) {
			t.Fatal(err)
		}
	}
	lv, _ := s.StockLevels(ctx, sc.TenantID, sc.BranchID)
	if ok != 2 || lv[p.ID] != 2 {
		t.Fatalf("berhasil=%d saldo=%d (harus 2 dan 2)", ok, lv[p.ID])
	}

	mv, err := s.StockMovements(ctx, sc, p.ID, 50)
	if err != nil || len(mv) != 4 { // opening, restock, 2 serentak
		t.Fatalf("riwayat: %d %v", len(mv), err)
	}
	last := mv[len(mv)-1]
	if last.Reason != "opening" || last.Delta != 5 {
		t.Fatalf("terlama = opening: %+v", last)
	}
	if mv[len(mv)-2].Reason != "adjustment" || mv[len(mv)-2].Note != "restock" || mv[len(mv)-2].By == "" {
		t.Fatalf("catatan dan pelaku harus ikut: %+v", mv[len(mv)-2])
	}
}

func TestAuditLogOnPostgres(t *testing.T) {
	s, u := openTestDB(t)
	ctx := context.Background()
	sc := store.Scope{TenantID: u.TenantID, BranchID: u.BranchID, UserID: u.ID}
	p, err := s.CreateProduct(ctx, sc, domain.Product{SKU: "AUD-" + domain.NewUUID()[:8], Name: "Uji audit", Price: 1}, 5)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.AdjustStock(ctx, sc, p.ID, -2, "rusak"); err != nil {
		t.Fatal(err)
	}
	log, err := s.AuditLog(ctx, u.TenantID, 5)
	if err != nil || len(log) == 0 {
		t.Fatalf("audit: %d %v", len(log), err)
	}
	e := log[0]
	if e.Action != "stock.adjust" || e.EntityID != p.ID || e.Actor == "" || e.Meta["note"] != "rusak" {
		t.Fatalf("entri terbaru salah: %+v", e)
	}
	if other, _ := s.AuditLog(ctx, domain.NewUUID(), 5); len(other) != 0 {
		t.Fatalf("tenant lain harus kosong: %d", len(other))
	}
}
