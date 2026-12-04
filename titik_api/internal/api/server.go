// Package api: HTTP handler (net/http, ServeMux Go 1.22+).
package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/titik-pos/titik-api/internal/auth"
	"github.com/titik-pos/titik-api/internal/domain"
	"github.com/titik-pos/titik-api/internal/store"
)

type Server struct {
	Store       store.Store
	Secret      []byte
	TokenTTL    time.Duration
	RefreshTTL  time.Duration
	AllowOrigin string // origin CORS yang diizinkan, dipisah koma, mis. https://a.github.io,http://localhost:3000
	Log         *slog.Logger
	Now         func() time.Time

	limiter *limiter
	dummy   string // hash palsu agar waktu login sama untuk email tak dikenal
}

func New(st store.Store, secret []byte, log *slog.Logger) *Server {
	d, _ := auth.Hash("dummy")
	return &Server{
		dummy: d, Store: st, Secret: secret, TokenTTL: 12 * time.Hour, RefreshTTL: 30 * 24 * time.Hour,
		Log: log, Now: time.Now, limiter: newLimiter(8, time.Minute),
	}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", s.health)
	mux.HandleFunc("POST /v1/auth/login", s.login)
	mux.HandleFunc("POST /v1/auth/refresh", s.refresh)
	mux.HandleFunc("POST /v1/auth/logout", s.logout)

	mux.Handle("GET /v1/me", s.authed(s.me))
	mux.Handle("POST /v1/me/password", s.authed(s.changePassword))
	mux.Handle("GET /v1/users", s.authed(s.listUsers))
	mux.Handle("POST /v1/users", s.authed(s.createUser))
	mux.Handle("PATCH /v1/users/{id}", s.authed(s.updateUser))
	mux.Handle("GET /v1/profile", s.authed(s.profile))
	mux.Handle("GET /v1/products", s.authed(s.listProducts))
	mux.Handle("POST /v1/products", s.authed(s.createProduct))
	mux.Handle("PATCH /v1/products/{id}", s.authed(s.updateProduct))
	mux.Handle("GET /v1/stock", s.authed(s.stock))
	mux.Handle("POST /v1/stock/adjustments", s.authed(s.adjustStock))
	mux.Handle("GET /v1/stock/movements", s.authed(s.stockMovements))
	mux.Handle("GET /v1/audit", s.authed(s.auditLog))
	mux.Handle("POST /v1/sync/push", s.authed(s.syncPush))
	mux.Handle("GET /v1/sync/pull", s.authed(s.syncPull))
	mux.Handle("GET /v1/transactions", s.authed(s.listTransactions))
	mux.Handle("GET /v1/transactions/{id}", s.authed(s.getTransaction))
	mux.Handle("POST /v1/transactions/{id}/returns", s.authed(s.createReturn))

	return s.recoverer(s.cors(s.logging(mux)))
}

// ---------- helper respon ----------

type apiError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]apiError{"error": {Code: code, Message: msg}})
}

func (s *Server) storeErr(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, store.ErrNotFound):
		writeErr(w, 404, "not_found", "data tidak ditemukan")
	case errors.Is(err, store.ErrConflict):
		writeErr(w, 409, "conflict", "data sudah ada")
	case errors.Is(err, domain.ErrInvalid):
		writeErr(w, 422, "invalid", err.Error())
	default:
		s.Log.Error("store", "err", err, "path", r.URL.Path)
		writeErr(w, 500, "internal", "terjadi kesalahan server")
	}
}

func decode(w http.ResponseWriter, r *http.Request, dst any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 1<<20)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		writeErr(w, 400, "bad_json", "body JSON tidak valid: "+err.Error())
		return false
	}
	return true
}

// ---------- middleware ----------

type ctxKey struct{}

func (s *Server) authed(h func(http.ResponseWriter, *http.Request, auth.Claims)) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tok, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok {
			writeErr(w, 401, "unauthorized", "token diperlukan")
			return
		}
		c, err := auth.Parse(s.Secret, tok, s.Now())
		if err != nil {
			writeErr(w, 401, "unauthorized", err.Error())
			return
		}
		// Akun diperiksa di setiap permintaan: akun nonaktif langsung ditolak dan perubahan
		// peran berlaku seketika, tanpa menunggu token (12 jam) kedaluwarsa.
		u, err := s.Store.UserByID(r.Context(), c.Sub)
		switch {
		case errors.Is(err, store.ErrNotFound):
			writeErr(w, 401, "unauthorized", "akun tidak aktif")
			return
		case err != nil:
			s.storeErr(w, r, err)
			return
		}
		c.Role, c.Branch, c.Tenant = string(u.Role), u.BranchID, u.TenantID
		h(w, r.WithContext(context.WithValue(r.Context(), ctxKey{}, c)), c)
	})
}

func scopeOf(c auth.Claims) store.Scope {
	return store.Scope{TenantID: c.Tenant, BranchID: c.Branch, UserID: c.Sub}
}

func (s *Server) recoverer(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if v := recover(); v != nil {
				s.Log.Error("panic", "v", v, "path", r.URL.Path)
				writeErr(w, 500, "internal", "terjadi kesalahan server")
			}
		}()
		next.ServeHTTP(w, r)
	})
}

func (s *Server) cors(next http.Handler) http.Handler {
	allowed := map[string]bool{}
	for _, o := range strings.Split(s.AllowOrigin, ",") {
		if o = strings.TrimSpace(o); o != "" {
			allowed[o] = true
		}
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if o := r.Header.Get("Origin"); o != "" && allowed[o] {
			h := w.Header()
			h.Set("Access-Control-Allow-Origin", o)
			h.Add("Vary", "Origin")
			h.Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
			h.Set("Access-Control-Allow-Methods", "GET, POST, PATCH, OPTIONS")
			h.Set("Access-Control-Max-Age", "600")
		}
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

type statusWriter struct {
	http.ResponseWriter
	code int
}

func (w *statusWriter) WriteHeader(c int) { w.code = c; w.ResponseWriter.WriteHeader(c) }

func (s *Server) logging(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		sw := &statusWriter{ResponseWriter: w, code: 200}
		next.ServeHTTP(sw, r)
		s.Log.Info("http", "method", r.Method, "path", r.URL.Path, "status", sw.code, "ms", time.Since(start).Milliseconds())
	})
}

// limiter: pembatas percobaan sederhana (per kunci, jendela tetap). Cukup untuk
// satu instance; ganti ke Redis saat horizontal scaling.
type limiter struct {
	mu     sync.Mutex
	max    int
	window time.Duration
	hits   map[string][]time.Time
}

func newLimiter(max int, window time.Duration) *limiter {
	return &limiter{max: max, window: window, hits: map[string][]time.Time{}}
}

func (l *limiter) allow(key string, now time.Time) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	keep := l.hits[key][:0]
	for _, t := range l.hits[key] {
		if now.Sub(t) < l.window {
			keep = append(keep, t)
		}
	}
	if len(keep) >= l.max {
		l.hits[key] = keep
		return false
	}
	l.hits[key] = append(keep, now)
	return true
}
