package main

import (
	"context"
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestWatchIsland(t *testing.T) {
	f := mailSetup(t)
	u := "apple-" + strings.Repeat("a", 30)
	c := credential{Salt: random(16), Hash: random(32)}
	if err := publishCredential(f.g.dir, u, c, false); err != nil {
		t.Fatal(err)
	}
	device := "00000000-0000-4000-8000-000000000010"
	task := strings.Repeat("b", 32)
	now := time.Now()
	key := u + "/" + device + "/" + task
	sub := watchRecord{Environment: "development", Token: strings.Repeat("c", 64), Completed: true, Source: "Codex", Expires: now.Add(time.Hour).Unix()}
	if err := f.g.biz.db.Update(func(tx *bolt.Tx) error { return save(tx, "task-watch", key, sub) }); err != nil {
		t.Fatal(err)
	}
	reg := islandRegistration{LiveToken: strings.Repeat("a", 128), Started: float64(now.Unix() - 978307200), Count: 2}
	post := func(token, env string) int {
		b, _ := json.Marshal(map[string]any{"island": reg, "token": token, "environment": env})
		req := httptest.NewRequest("POST", "/v1/watch/"+device+"/"+task+"/island", strings.NewReader(string(b)))
		req.Header.Set("Authorization", "Bearer "+f.g.issue(u, c, "session", time.Hour))
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, req)
		return w.Code
	}
	if post(sub.Token, "production") != 409 || post(strings.Repeat("e", 64), "development") != 409 {
		t.Fatal("wrong phone accepted")
	}
	if x := post(sub.Token, sub.Environment); x != 204 {
		t.Fatal(x)
	}
	if err := f.g.biz.db.View(func(tx *bolt.Tx) error { return load(tx, "task-watch", key, &sub) }); err != nil || sub.Island != reg {
		t.Fatal(err)
	}
	for _, kind := range []string{"running", "turn_finished", "input_required", "approval", "failed", "finished"} {
		req, err := islandRequest(context.Background(), sub, kind, "", task, "test", now)
		if err != nil || req == nil {
			t.Fatal(err)
		}
		if req.URL.Host != "api.sandbox.push.apple.com" || req.Header.Get("apns-topic") != "org.example.community.mobile.push-type.liveactivity" || req.Header.Get("apns-push-type") != "liveactivity" || !strings.HasSuffix(req.URL.Path, reg.LiveToken) {
			t.Fatal("incorrect push destination")
		}
		var body struct {
			APS struct {
				Event string
				State struct {
					EventKind, EventSource string
					Delivered              float64
				} `json:"content-state"`
			}
		}
		if err = json.NewDecoder(req.Body).Decode(&body); err != nil || body.APS.State.EventKind != kind || body.APS.State.EventSource != "Codex" || body.APS.State.Delivered != reg.Started || body.APS.Event != "update" {
			t.Fatal(err, body)
		}
	}
	sub.Island.Count = 1
	req, err := islandRequest(context.Background(), sub, "turn_failed", "", task, "test", now)
	if err != nil || req == nil {
		t.Fatal("missing turn failure", err)
	}
	var failure struct {
		APS struct {
			Event string
			State struct{ EventKind string } `json:"content-state"`
		}
	}
	if err = json.NewDecoder(req.Body).Decode(&failure); err != nil || failure.APS.Event != "update" || failure.APS.State.EventKind != "failed" {
		t.Fatal("failure ended live activity", err, failure)
	}
	if taskClass("turn_failed") != "failure" || (watchRecord{MuteFailure: true}).enabled("turn_failed") {
		t.Fatal("wrong failure category")
	}
	if sub.enabled("running") {
		t.Fatal("running must never trigger an alert")
	}
	sub.Completed = false
	if r, _ := islandRequest(context.Background(), sub, "running", "", task, "test", now); r != nil {
		t.Fatal("running without completion would leave a stale state")
	}
	if r, _ := islandRequest(context.Background(), sub, "turn_finished", "", task, "test", now); r != nil {
		t.Fatal("muted event")
	}
}
