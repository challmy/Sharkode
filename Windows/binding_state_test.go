package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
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

func TestBindingStateInterrupted(t *testing.T) {
	for _, tc := range []struct {
		name                       string
		failures, status, requests int
		want                       string
	}{
		{"recover", 1, 200, 2, "active"},
		{"persistent", 2, 200, 2, ""},
		{"expired", 0, 401, 1, ""},
		{"expired after retry", 1, 401, 2, ""},
		{"rate limited", 0, 429, 1, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var count atomic.Int32
			s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var body struct{ Device string }
				if json.NewDecoder(r.Body).Decode(&body) != nil || body.Device != "d" || r.Header.Get("Authorization") != "Bearer t" {
					t.Error("missing binding credentials")
				}
				if int(count.Add(1)) <= tc.failures {
					panic(http.ErrAbortHandler)
				}
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(`{"state":"active"}`))
			}))
			defer s.Close()
			got, err := (profile{Server: s.URL, Device: "d", Token: "t"}).bindingState(context.Background())
			if got != tc.want || int(count.Load()) != tc.requests || (err != nil) != (tc.want == "") {
				t.Fatalf("state=%q err=%v attempts=%d", got, err, count.Load())
			}
			if tc.status != 200 && err != accountStatusError(tc.status) {
				t.Fatalf("lost status: %v", err)
			}
			if tc.failures == 2 && err.Error() != "核对绑定时连接中断，请重新生成绑定码。若多次出现，请检查代理或切换网络。" {
				t.Fatal(err)
			}
		})
	}
}
