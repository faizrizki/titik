package auth

import (
	"testing"
	"time"
)

var secret = []byte("rahasia-uji-rahasia-uji-rahasia")

func TestTokenRoundTrip(t *testing.T) {
	now := time.Now()
	tok, err := Issue(secret, Claims{Sub: "u1", Tenant: "t1", Role: "owner"}, time.Hour, now)
	if err != nil {
		t.Fatal(err)
	}
	c, err := Parse(secret, tok, now)
	if err != nil || c.Sub != "u1" || c.Tenant != "t1" || c.Role != "owner" {
		t.Fatalf("c=%+v err=%v", c, err)
	}
	if _, err := Parse(secret, tok, now.Add(2*time.Hour)); err != ErrExpired {
		t.Fatalf("harus kedaluwarsa, dapat %v", err)
	}
	if _, err := Parse([]byte("kunci-lain"), tok, now); err != ErrInvalidToken {
		t.Fatalf("kunci beda harus ditolak, dapat %v", err)
	}
	if _, err := Parse(secret, tok+"x", now); err == nil {
		t.Fatal("token diubah harus ditolak")
	}
}

func TestHashVerify(t *testing.T) {
	h, err := Hash("1234")
	if err != nil {
		t.Fatal(err)
	}
	if !Verify("1234", h) || Verify("1235", h) || Verify("1234", "bukan-hash") {
		t.Fatal("verifikasi hash salah")
	}
	h2, _ := Hash("1234")
	if h == h2 {
		t.Fatal("salt harus acak")
	}
}
