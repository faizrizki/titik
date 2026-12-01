// Package auth: token HS256 dan hash kata sandi/PIN (PBKDF2-SHA256), hanya stdlib.
package auth

import (
	"crypto/hmac"
	"crypto/pbkdf2"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

type Claims struct {
	Sub    string `json:"sub"`
	Tenant string `json:"tid"`
	Branch string `json:"bid"`
	Role   string `json:"role"`
	Exp    int64  `json:"exp"`
}

var (
	ErrInvalidToken = errors.New("token tidak valid")
	ErrExpired      = errors.New("token kedaluwarsa")
)

var b64 = base64.RawURLEncoding

const header = `{"alg":"HS256","typ":"JWT"}`

func sign(secret []byte, msg string) string {
	m := hmac.New(sha256.New, secret)
	m.Write([]byte(msg))
	return b64.EncodeToString(m.Sum(nil))
}

// Issue membuat token bertanda tangan.
func Issue(secret []byte, c Claims, ttl time.Duration, now time.Time) (string, error) {
	c.Exp = now.Add(ttl).Unix()
	body, err := json.Marshal(c)
	if err != nil {
		return "", err
	}
	msg := b64.EncodeToString([]byte(header)) + "." + b64.EncodeToString(body)
	return msg + "." + sign(secret, msg), nil
}

// Parse memverifikasi tanda tangan dan masa berlaku.
func Parse(secret []byte, token string, now time.Time) (Claims, error) {
	var c Claims
	parts := strings.Split(token, ".")
	if len(parts) != 3 {
		return c, ErrInvalidToken
	}
	want := sign(secret, parts[0]+"."+parts[1])
	if subtle.ConstantTimeCompare([]byte(want), []byte(parts[2])) != 1 {
		return c, ErrInvalidToken
	}
	hdr, err := b64.DecodeString(parts[0])
	if err != nil || string(hdr) != header {
		return c, ErrInvalidToken
	}
	body, err := b64.DecodeString(parts[1])
	if err != nil || json.Unmarshal(body, &c) != nil {
		return c, ErrInvalidToken
	}
	if now.Unix() >= c.Exp {
		return c, ErrExpired
	}
	return c, nil
}

const iterations = 120_000

// Hash menghasilkan "pbkdf2$iter$salt$hash".
func Hash(secret string) (string, error) {
	salt := make([]byte, 16)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	return hashWith(secret, salt, iterations)
}

func hashWith(secret string, salt []byte, iter int) (string, error) {
	k, err := pbkdf2.Key(sha256.New, secret, salt, iter, 32)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("pbkdf2$%d$%s$%s", iter, b64.EncodeToString(salt), b64.EncodeToString(k)), nil
}

// Verify membandingkan secret dengan hash tersimpan (constant time).
func Verify(secret, stored string) bool {
	p := strings.Split(stored, "$")
	if len(p) != 4 || p[0] != "pbkdf2" {
		return false
	}
	iter, err := strconv.Atoi(p[1])
	if err != nil || iter <= 0 {
		return false
	}
	salt, err := b64.DecodeString(p[2])
	if err != nil {
		return false
	}
	got, err := hashWith(secret, salt, iter)
	if err != nil {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(got), []byte(stored)) == 1
}
