package main

import (
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestRefreshExistingWatchRegistration(t *testing.T) {
	f := mailSetup(t)
	u := "apple-" + strings.Repeat("a", 30)
	c := credential{Salt: random(16), Hash: random(32)}
	if err := publishCredential(f.g.dir, u, c, false); err != nil {
		t.Fatal(err)
	}
	device := "00000000-0000-4000-8000-000000000010"
	task := strings.Repeat("b", 32)
	key := u + "/" + device + "/" + task
	initial := watchRecord{Environment: "development", Token: strings.Repeat("c", 64), Window: "window", Completed: true, MuteApproval: true, Last: "previous", Expires: time.Now().Add(time.Hour).Unix()}
	for _, active := range []bool{true, false} {
		if !active {
			initial.Expires = time.Now().Add(-time.Hour).Unix()
		}
		if err := f.g.biz.db.Update(func(tx *bolt.Tx) error { return save(tx, "task-watch", key, initial) }); err != nil {
			t.Fatal(err)
		}
		token := strings.Repeat("d", 64)
		req := httptest.NewRequest("POST", "/v1/watch/"+device+"/"+task+"/status", strings.NewReader(`{"environment":"production","token":"`+token+`"}`))
		req.Header.Set("Authorization", "Bearer "+f.g.issue(u, c, "session", time.Hour))
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, req)
		if w.Code != 200 {
			t.Fatalf("HTTP %d", w.Code)
		}
		expected := initial
		if active {
			expected.Environment = "production"
			expected.Token = token
		}
		var actual watchRecord
		if err := f.g.biz.db.View(func(tx *bolt.Tx) error { return load(tx, "task-watch", key, &actual) }); err != nil || actual != expected {
			t.Fatal("unexpected watch record", err)
		}
	}
}

// Settings must work without a live host, its original window or a new APNs token.
func TestCancelWatchWithoutHost(t *testing.T) {
	f := mailSetup(t)
	user := "apple-" + strings.Repeat("b", 30)
	cred := credential{Salt: random(16), Hash: random(32)}
	if err := publishCredential(f.g.dir, user, cred, false); err != nil {
		t.Fatal(err)
	}
	primary, second := "00000000-0000-4000-8000-000000000010", "00000000-0000-4000-8000-000000000011"
	task := strings.Repeat("c", 32)
	rec := watchRecord{Window: "closed", Source: "Codex", Token: strings.Repeat("d", 64), Environment: "production", Expires: time.Now().Add(time.Hour).Unix()}
	if err := f.g.biz.db.Update(func(tx *bolt.Tx) error {
		for _, dev := range []string{primary, second} {
			if e := save(tx, "task-watch", user+"/"+dev+"/"+task, rec); e != nil {
				return e
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	token := f.g.issue(user, cred, "session", time.Hour)
	check := func(device, op string, status int, match string) {
		t.Helper()
		req := httptest.NewRequest("POST", "/v1/watch/"+device+"/"+task+"/"+op, strings.NewReader("{}"))
		req.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, req)
		if w.Code != status || !strings.Contains(w.Body.String(), match) || strings.Contains(w.Body.String(), rec.Token) {
			t.Fatalf("%s %d", op, w.Code)
		}
	}
	check(primary, "status", 200, `"active":true`)
	check(primary, "cancel", 204, "")
	check(primary, "cancel", 204, "")
	check(primary, "status", 200, `"active":false`)
	check(second, "status", 200, `"active":true`)
}

func TestIslandPriorityScope(t *testing.T) {
	f := mailSetup(t)
	now := time.Now().Unix()
	base := watchRecord{Token: "phone", Environment: "development", Expires: now + 3600}
	base.Island.LiveToken = "island"
	if err := f.g.biz.db.Update(func(tx *bolt.Tx) error {
		for i, key := range []string{"u/mac/a", "u/mac/b", "u/pc/c", "u/pc/d", "other/mac/e", "u/pc/f"} {
			r := base
			r.PendingKind = "approval"
			r.Last = key
			r.PendingAt = now - 10 + int64(i)
			switch i {
			case 1:
				r.Token = "other"
			case 2:
				r.Island.LiveToken = "other"
			case 3:
				r.MuteApproval = true
			case 5:
				r.PendingAt = now - 901
			}
			if err := save(tx, "task-watch", key, r); err != nil {
				return err
			}
		}
		if got := priorityWatch(tx, "u/", "u/mac/z", base, now); got.islandTask != "mac/a" {
			t.Fatalf("wrong decision: %q", got.islandTask)
		}
		if got := priorityWatch(tx, "u/", "u/mac/a", base, now); got.Last != "" {
			t.Fatal("resolved decision persisted")
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}
