package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestBindingStateBeforeDisplayingCode(t *testing.T) {
	for _, tc := range []struct {
		name, body, want string
		code             int
	}{
		{"existing", `{"state":"active"}`, "active", 200},
		{"removed", `{"state":"revoked"}`, "revoked", 200},
		{"unexpected", `{"state":"unknown"}`, "", 200},
		{"unavailable", "", "", 503},
		{"credential expired", "", "", 401},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var v struct{ Device string }
				if r.Method != "POST" || r.URL.Path != "/v1/commerce/binding-state" || r.Header.Get("Authorization") != "Bearer test-token" || json.NewDecoder(r.Body).Decode(&v) != nil || v.Device != "test-device" {
					t.Error("unexpected binding state request")
				}
				w.WriteHeader(tc.code)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer s.Close()
			result, err := (profile{Server: s.URL, Token: "test-token", Device: "test-device"}).bindingState(context.Background())
			if result != tc.want || (err != nil) != (tc.want == "") {
				t.Fatalf("unexpected binding result %q, error %v", result, err)
			}
		})
	}
}

func TestPullExitsOnExpiredCredential(t *testing.T) {
	s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(401) }))
	defer s.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	expired := 0
	(profile{Server: s.URL, Device: "test-device", Token: "expired"}).work(ctx, nil, nil, func(bool) { t.Fatal("unexpected reconnect") }, func() { expired++ })
	if expired != 1 {
		t.Fatal(expired)
	}
}

func TestBrokenPullReconnectsBeforeOldBackoff(t *testing.T) {
	hits := make(chan time.Time, 3)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/devices/test/pull" {
			t.Error("unexpected replay", r.URL.Path)
		}
		hits <- time.Now()
		if len(hits) == 1 {
			panic(http.ErrAbortHandler)
		}
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	expired := false
	profile{Device: "test", Server: srv.URL}.work(ctx, nil, nil, func(bool) {}, func() { expired = true })
	if !expired || len(hits) != 2 {
		t.Fatal("expected one retry and credential stop", len(hits))
	}
	start := <-hits
	if elapsed := (<-hits).Sub(start); elapsed < 200*time.Millisecond || elapsed >= 2*time.Second {
		t.Fatal(elapsed)
	}
}
