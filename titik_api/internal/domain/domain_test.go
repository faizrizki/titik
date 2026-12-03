package domain

import (
	"errors"
	"testing"
)

func line(qty int, price int64) SaleLine {
	return SaleLine{ProductID: NewUUID(), Qty: qty, UnitPrice: price}
}

func validSale() Sale {
	return Sale{ID: NewUUID(), ShiftID: NewUUID(), Method: Cash, Paid: 100000,
		Lines: []SaleLine{line(2, 18000), line(1, 15000)}, Discount: 1000}
}

func TestSaleTotals(t *testing.T) {
	s := validSale()
	if s.Subtotal() != 51000 || s.Total() != 50000 || s.Change() != 50000 {
		t.Fatalf("subtotal=%d total=%d change=%d", s.Subtotal(), s.Total(), s.Change())
	}
	if err := s.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestSaleValidation(t *testing.T) {
	cases := map[string]func(*Sale){
		"tanpa item":    func(s *Sale) { s.Lines = nil },
		"qty nol":       func(s *Sale) { s.Lines[0].Qty = 0 },
		"harga negatif": func(s *Sale) { s.Lines[0].UnitPrice = -1 },
		"diskon besar":  func(s *Sale) { s.Discount = 999999 },
		"uang kurang":   func(s *Sale) { s.Paid = 100 },
		"metode aneh":   func(s *Sale) { s.Method = "kripto" },
		"id bukan uuid": func(s *Sale) { s.ID = "abc" },
	}
	for name, mut := range cases {
		s := validSale()
		mut(&s)
		if err := s.Validate(); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: harus ErrInvalid, dapat %v", name, err)
		}
	}
	q := validSale()
	q.Method, q.Paid = QRIS, 0
	if err := q.Validate(); err != nil {
		t.Errorf("QRIS tidak butuh Paid: %v", err)
	}
}

func TestPlanReturn(t *testing.T) {
	s := validSale()
	tx := Transaction{Sale: s, Status: StatusPaid}
	p := s.Lines[0].ProductID

	// Diskon transaksi Rp1.000 ikut proporsional: 50.000 x 18.000/51.000 = 17.647.
	_, amt, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{p, 1}})
	if err != nil || amt != 17647 {
		t.Fatalf("amt=%d err=%v", amt, err)
	}
	if _, _, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{p, 3}}); err == nil {
		t.Fatal("qty melebihi penjualan harus ditolak")
	}
	if _, _, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{NewUUID(), 1}}); err == nil {
		t.Fatal("produk asing harus ditolak")
	}
	_, amt, err = PlanReturn(tx, ReturnVoid, nil)
	if err != nil || amt != 50000 {
		t.Fatalf("void amt=%d err=%v", amt, err)
	}
	tx.Status = StatusVoided
	if _, _, err := PlanReturn(tx, ReturnVoid, nil); err == nil {
		t.Fatal("void ganda harus ditolak")
	}
}

// Angka acuan dari fungsi refundAmount di aplikasi (titik_mobile/test/refund_golden_test.dart).
// Server harus identik dengan aplikasi (BR-11).
func TestPlanReturnParityWithApp(t *testing.T) {
	a, b := NewUUID(), NewUUID()
	sale := Sale{
		ID: NewUUID(), ShiftID: NewUUID(), Method: Cash, Paid: 60000,
		Discount: 4600, Tax: 5104, // diskon item 3.600 + diskon transaksi 1.000; pajak 11%
		Lines: []SaleLine{
			{ProductID: a, Qty: 2, UnitPrice: 18000, LineDiscount: 3600},
			{ProductID: b, Qty: 1, UnitPrice: 15000},
		},
	}
	if err := sale.Validate(); err != nil {
		t.Fatal(err)
	}
	if sale.Total() != 51504 {
		t.Fatalf("total=%d", sale.Total())
	}
	tx := Transaction{Sale: sale, Status: StatusPaid, ReturnedQty: map[string]int{}}
	var sum int64
	for i, step := range []struct {
		pid  string
		want int64
	}{{a, 17603}, {b, 16298}, {a, 17603}} {
		items, amt, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{step.pid, 1}})
		if err != nil || amt != step.want {
			t.Fatalf("langkah %d: amt=%d (harap %d) err=%v", i+1, amt, step.want, err)
		}
		tx.Refunded += amt
		sum += amt
		tx.ReturnedQty[items[0].ProductID] += items[0].Qty
	}
	if sum != sale.Total() {
		t.Fatalf("retur kumulatif %d harus = total %d", sum, sale.Total())
	}
	if _, _, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{a, 1}}); err == nil {
		t.Fatal("semua sudah diretur: retur lagi harus ditolak")
	}
}

func TestPlanReturnRulesAfterPartial(t *testing.T) {
	a := NewUUID()
	sale := Sale{ID: NewUUID(), ShiftID: NewUUID(), Method: Cash, Paid: 100000,
		Lines: []SaleLine{{ProductID: a, Qty: 3, UnitPrice: 10000}}}
	tx := Transaction{Sale: sale, Status: StatusPaid, ReturnedQty: map[string]int{}}

	_, amt, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{a, 2}})
	if err != nil || amt != 20000 {
		t.Fatalf("amt=%d err=%v", amt, err)
	}
	tx.Refunded, tx.ReturnedQty[a], tx.Status = 20000, 2, StatusReturned

	// qty dibatasi SISA (1), bukan total terjual (3)
	if _, _, err := PlanReturn(tx, ReturnPartial, []ReturnItem{{a, 2}}); err == nil {
		t.Fatal("qty melebihi sisa harus ditolak")
	}
	// void setelah retur sebagian ditolak (sama dengan aplikasi)
	if _, _, err := PlanReturn(tx, ReturnVoid, nil); err == nil {
		t.Fatal("void setelah retur sebagian harus ditolak")
	}
	// item ganda digabung; sisa 1 diretur menghabiskan nilai
	_, amt, err = PlanReturn(tx, ReturnPartial, []ReturnItem{{a, 1}})
	if err != nil || amt != 10000 {
		t.Fatalf("sisa: amt=%d err=%v", amt, err)
	}
}

func TestSaleValidationDiscountAndTax(t *testing.T) {
	cases := map[string]func(*Sale){
		"diskon item negatif":            func(s *Sale) { s.Lines[0].LineDiscount = -1 },
		"diskon item > nilai baris":      func(s *Sale) { s.Lines[0].LineDiscount = 999999 },
		"diskon item > total diskon":     func(s *Sale) { s.Lines[0].LineDiscount = 5000; s.Discount = 1000 },
		"pajak negatif":                  func(s *Sale) { s.Tax = -1 },
		"pajak melebihi nilai transaksi": func(s *Sale) { s.Tax = s.Subtotal() - s.Discount + 1 },
	}
	for name, mut := range cases {
		s := validSale()
		mut(&s)
		if err := s.Validate(); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: harus ErrInvalid, dapat %v", name, err)
		}
	}
	s := validSale()
	s.Tax, s.Paid = 5000, 50000 // total = 51.000 - 1.000 + 5.000 = 55.000 > uang diterima
	if err := s.Validate(); !errors.Is(err, ErrInvalid) {
		t.Errorf("uang kurang dari total+pajak harus ditolak: %v", err)
	}
}

func TestExpectedTaxHalfUp(t *testing.T) {
	cases := []struct {
		base int64
		bps  int
		want int64
	}{{0, 1100, 0}, {10000, 0, 0}, {10000, 1100, 1100}, {4545, 1100, 500}, {4544, 1100, 500}, {4500, 1100, 495}, {1, 1100, 0}, {46, 1100, 5}}
	for _, c := range cases {
		if got := ExpectedTax(c.base, c.bps); got != c.want {
			t.Errorf("ExpectedTax(%d,%d)=%d, mau %d", c.base, c.bps, got, c.want)
		}
	}
}
