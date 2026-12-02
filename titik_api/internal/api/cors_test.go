package api_test

import (
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/titik-pos/titik-api/internal/api"
	"github.com/titik-pos/titik-api/internal/store/mem"
)

func TestCORSMultipleOrigins(t *testing.T) {
	s := api.New(mem.New(), []byte("test-secret-test-secret-test-secret"), slog.New(slog.NewTextHandler(io.Discard, nil)))
	s.AllowOrigin = "https://faizrizki.github.io, http://localhost:3000"
	ts := httptest.NewServer(s.Handler())
	defer ts.Close()

	cases := []struct {
		origin string
		want   string
	}{
		{"https://faizrizki.github.io", "https://faizrizki.github.io"},
		{"http://localhost:3000", "http://localhost:3000"},
		{"https://jahat.example", ""},
		{"", ""},
	}
	for _, c := range cases {
		req, _ := http.NewRequest(http.MethodOptions, ts.URL+"/v1/auth/login", nil)
		if c.origin != "" {
			req.Header.Set("Origin", c.origin)
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if res.StatusCode != http.StatusNoContent {
			t.Errorf("origin %q: preflight status %d, mau 204", c.origin, res.StatusCode)
		}
		if got := res.Header.Get("Access-Control-Allow-Origin"); got != c.want {
			t.Errorf("origin %q: Allow-Origin = %q, mau %q", c.origin, got, c.want)
		}
	}
}
