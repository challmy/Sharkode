package main

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	bolt "go.etcd.io/bbolt"
)

func countsFixture(t testing.TB, n int) *gateway {
	t.Helper()
	dir := t.TempDir()
	biz, err := openBusiness(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { biz.db.Close() })
	g := &gateway{dir: dir, biz: biz}
	now := time.Now().Unix()
	rows := []customer{{Lifetime: true}, {GrantUntil: now + 3600}, {BenefitsPaused: true, Lifetime: true}, {Disabled: true, Lifetime: true}, {SubscriptionUntil: now - 3600}, {}}
	err = biz.db.Update(func(tx *bolt.Tx) error {
		for i := 0; i < n; i++ {
			u := fmt.Sprintf("person-%05d", i)
			if err := os.WriteFile(filepath.Join(dir, "user-"+u), []byte("{}"), 0600); err != nil {
				return err
			}
			if err := save(tx, "accounts", u, rows[i%len(rows)]); err != nil {
				return err
			}
		}
		return save(tx, "accounts", "deleted-user", customer{Lifetime: true})
	})
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func TestOverviewCounts(t *testing.T) {
	g := countsFixture(t, 6)
	h := g.adminHandler()
	for _, url := range []string{"/api/overview/counts", "/api/overview?days=7"} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest("GET", url, nil))
		var data map[string]any
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &data) != nil || data["accounts"] != 6.0 || data["members"] != 2.0 {
			t.Fatal(url, w.Code, w.Body.String())
		}
		if url == "/api/overview/counts" && (len(data) != 2 || w.Header().Get("Cache-Control") != "no-store") {
			t.Fatal("unexpected counts response")
		}
	}
}

func BenchmarkOverviewCards(b *testing.B) {
	g := countsFixture(b, 3000)
	h := g.adminHandler()
	for _, url := range []string{"/api/overview/counts", "/api/overview?days=7"} {
		b.Run(url, func(b *testing.B) {
			for b.Loop() {
				w := httptest.NewRecorder()
				h.ServeHTTP(w, httptest.NewRequest("GET", url, nil))
				if w.Code != 200 {
					b.Fatal(w.Code)
				}
			}
		})
	}
}
