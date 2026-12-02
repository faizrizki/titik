// Command api menjalankan server HTTP titik.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/titik-pos/titik-api/internal/api"
	"github.com/titik-pos/titik-api/internal/store"
	"github.com/titik-pos/titik-api/internal/store/mem"
	"github.com/titik-pos/titik-api/internal/store/pg"
)

func env(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))
	if err := run(log); err != nil {
		log.Error("fatal", "err", err)
		os.Exit(1)
	}
}

func run(log *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	secret := env("JWT_SECRET", "")
	dsn := env("DATABASE_URL", "")

	var st store.Store
	if dsn == "" {
		// Mode pengembangan tanpa database: data hilang saat proses berhenti.
		log.Warn("DATABASE_URL kosong: memakai store in-memory (hanya untuk pengembangan)")
		m := mem.New()
		if _, _, err := m.Seed(); err != nil {
			return err
		}
		st = m
		if secret == "" {
			// Rahasia acak per proses: token tidak bisa dipalsukan dari nilai di kode,
			// dan sesi memang ikut hilang bersama data in-memory saat restart.
			b := make([]byte, 32)
			if _, err := rand.Read(b); err != nil {
				return err
			}
			secret = hex.EncodeToString(b)
		}
	} else {
		p, err := pg.Open(ctx, dsn)
		if err != nil {
			return err
		}
		defer p.Close()
		if env("AUTO_MIGRATE", "true") == "true" {
			if err := p.Migrate(ctx); err != nil {
				return err
			}
		}
		if env("SEED_DEMO", "false") == "true" {
			log.Warn("SEED_DEMO aktif: membuat akun demo (jangan di produksi)")
			if err := p.Seed(ctx); err != nil {
				return err
			}
		}
		st = p
	}
	if len(secret) < 32 {
		return errors.New("JWT_SECRET wajib diisi minimal 32 karakter")
	}

	srv := api.New(st, []byte(secret), log)
	srv.AllowOrigin = env("CORS_ORIGIN", "http://localhost:3000")

	httpSrv := &http.Server{
		Addr:              ":" + env("PORT", "8080"),
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}
	errc := make(chan error, 1)
	go func() {
		log.Info("listening", "addr", httpSrv.Addr)
		errc <- httpSrv.ListenAndServe()
	}()
	select {
	case err := <-errc:
		return err
	case <-ctx.Done():
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		return httpSrv.Shutdown(shutdown)
	}
}
