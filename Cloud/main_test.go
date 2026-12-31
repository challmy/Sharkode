package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestPublicGatewayIsolation(t *testing.T) {
	g := &gateway{dir: t.TempDir(), signing: random(32), lanes: map[string]*lane{}, attempts: map[string][]time.Time{}, polls: make(chan struct{}, 16), requests: make(chan struct{}, 16), auth: make(chan struct{}, 2)}
	for _, u := range []string{"first", "second"} {
		salt := random(16)
		b, _ := json.Marshal(credential{Salt: salt, Hash: derive("test password", salt)})
		if err := os.WriteFile(filepath.Join(g.dir, "user-"+u), b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	s := httptest.NewServer(g.handler())
	defer s.Close()
	post := func(path, token string, v any, traffic ...string) (int, []byte) {
		b, _ := json.Marshal(v)
		r, _ := http.NewRequest("POST", s.URL+path, bytes.NewReader(b))
		if len(traffic) > 0 {
			r.Header.Set("X-Sharkode-Traffic", traffic[0])
		}
		if token != "" {
			r.Header.Set("Authorization", "Bearer "+token)
		}
		res, e := s.Client().Do(r)
		if e != nil {
			return 0, nil
		}
		defer res.Body.Close()
		var out bytes.Buffer
		out.ReadFrom(res.Body)
		return res.StatusCode, out.Bytes()
	}
	login := func(u, p string) string {
		code, body := post("/v1/login", "", map[string]string{"username": u, "password": p})
		if code != 200 {
			return ""
		}
		var v map[string]string
		json.Unmarshal(body, &v)
		return v["token"]
	}
	a, b := login("first", "test password"), login("second", "test password")
	if a == "" || b == "" || login("first", "wrong") != "" {
		t.Fatal("login")
	}
	path := "/v1/devices/00000000-0000-4000-8000-000000000001/"
	packet := envelope{"abcd1234-0000-4000-8000-000000000002", "ciphertext"}
	if code, _ := post(path+"pull", "invalid", nil); code != 401 {
		t.Fatal("unauthenticated pull")
	}
	done := make(chan int, 1)
	go func() { code, _ := post(path+"call", a, packet); done <- code }()
	code, raw := post(path+"pull", a, nil)
	if code != 200 || !bytes.Contains(raw, []byte(packet.Data)) {
		t.Fatal("routing")
	}
	// Android sends lowercase UUIDs, while Swift re-encodes them in uppercase.
	macReply := envelope{"ABCD1234-0000-4000-8000-000000000002", "reply"}
	if code, _ := post(path+"reply", b, macReply); code != 410 {
		t.Fatal("cross-account response accepted")
	}
	if code, _ := post(path+"reply", a, macReply); code != 204 {
		t.Fatalf("Mac reply to Android got %d", code)
	}
	if <-done != 200 {
		t.Fatal("missing response")
	}
	go func() { code, _ := post(path+"call", a, packet, "attachment"); done <- code }()
	code, raw = post(path+"pull", a, nil)
	if code != 200 || !bytes.Contains(raw, []byte(packet.Data)) {
		t.Fatal("attachment lane")
	}
	if code, _ := post(path+"reply", a, packet); code != 204 || <-done != 200 {
		t.Fatal("attachment receipt")
	}
	if err := os.Remove(filepath.Join(g.dir, "user-first")); err != nil {
		t.Fatal(err)
	}
	if code, _ := post(path+"pull", a, nil); code != 401 {
		t.Fatal("revoked account")
	}
}

func TestRegisterAndAuthorizeComputer(t *testing.T) {
	g := &gateway{dir: t.TempDir(), signing: random(32), auth: make(chan struct{}, 2), polls: make(chan struct{}, 16), requests: make(chan struct{}, 2), attempts: map[string][]time.Time{}, lanes: map[string]*lane{}}
	var err error
	g.biz, err = openBusiness(g.dir)
	if err != nil {
		t.Fatal(err)
	}
	defer g.biz.db.Close()
	handler := g.handler()
	post := func(path, token string, body map[string]string, want int) map[string]string {
		t.Helper()
		raw, _ := json.Marshal(body)
		r := httptest.NewRequest("POST", "/v1/"+path, bytes.NewReader(raw))
		if token != "" {
			r.Header.Set("Authorization", "Bearer "+token)
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("%s got %d, want %d", path, w.Code, want)
		}
		var result map[string]string
		if w.Code == 200 && json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatal("response format")
		}
		return result
	}
	creds := map[string]string{"username": "first", "password": "test pass"}
	a := post("register", "", creds, 200)["token"]
	post("register", "", creds, 409)
	creds["username"] = "other"
	b := post("register", "", creds, 200)["token"]
	id := "00000000-0000-4000-8000-000000000001"
	body := map[string]string{"device": id}
	pair := post("enroll/start", "", body, 200)
	body["secret"] = pair["poll"]
	post("enroll/poll", "", body, 204)
	body["secret"] = pair["claim"]
	post("enroll/poll", "", body, 403)
	post("enroll/claim", "", body, 401)
	post("enroll/claim", a, body, 204)
	post("enroll/claim", a, body, 204)
	post("enroll/claim", b, body, 409)
	body["secret"] = pair["poll"]
	response := post("enroll/poll", "", body, 200)
	if response["username"] != "first" || response["token"] == "" {
		t.Fatal("wrong computer identity")
	}
	token := response["token"]
	metric := "routes/" + id + "/00000000-0000-4000-8000-000000000002/"
	post(metric+"direct", a, nil, 410)
	post(metric+"ice", a, nil, 410)
	post(metric+"arbitrary", a, nil, 400)
	for credential, want := range map[string]int{"": 401, token: 403, a: 204} {
		r := httptest.NewRequest("POST", "/v1/"+metric+"experience", strings.NewReader(`{"OS":"ios","Build":279,"Host":"macos","Desktop":279,"Network":"wifi","Kind":"open","Quality":"auto","Points":[{"Event":"attempt","Attempt":1}]}`))
		r.Header.Set("Authorization", "Bearer "+credential)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("experience status %d, expected %d", w.Code, want)
		}
	}
	post(metric+"attempt", a, nil, 204)
	g.routes.live.observe("first", id, "relay", 1024)
	post(metric+"ice", a, nil, 204)
	post(metric+"signal", a, nil, 204)
	rows := g.routes.dashboard(true)["relays"].([]relayRow)
	if len(rows) != 1 || rows[0].Bytes != 1024 || rows[0].Stage != "ice" || rows[0].Attempts != 1 {
		t.Fatal(rows)
	}
	if g.routes.live.snapshot()["direct"] != 0 {
		t.Fatal("attempt counted before first frame")
	}
	post(metric+"direct", a, nil, 204)
	if g.routes.live.snapshot()["direct"] != 1 {
		t.Fatal("legacy first frame missing")
	}
	g.routes.live.record("first", id, "relay")
	post(metric+"direct", a, nil, 204)
	if v := g.routes.live.snapshot(); v["direct"] != 0 || v["relay"] != 1 {
		t.Fatal("duplicate direct replaced relay", v)
	}
	check := func(credential, device, state string, status int) {
		t.Helper()
		got := post("commerce/binding-state", credential, map[string]string{"device": device}, status)
		if status == 200 && got["state"] != state {
			t.Fatalf("binding state = %v, expected %v", got, state)
		}
	}
	// Use a caller deadline so both real timeout paths can be exercised quickly.
	for _, picked := range []bool{false, true} {
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		raw, _ := json.Marshal(envelope{id, "opaque"})
		req := httptest.NewRequest("POST", "/v1/devices/"+id+"/call", bytes.NewReader(raw)).WithContext(ctx)
		req.Header.Set("Authorization", "Bearer "+a)
		done := make(chan int, 1)
		go func() { rec := httptest.NewRecorder(); handler.ServeHTTP(rec, req); done <- rec.Code }()
		if picked {
			post("devices/"+id+"/pull", token, nil, 200)
		}
		status := <-done
		cancel()
		if status != 504 {
			t.Fatalf("timeout returned %d", status)
		}
	}
	g.flushRoute()
	err = g.biz.db.View(func(tx *bolt.Tx) error {
		for _, k := range []string{"picked", "pickupTimeout", "replyTimeout", "direct", "attempt", "viewers", "firstDirect", "everDirect", "remoteActive"} {
			n, e := counter(tx, "/transport/"+routeDay()+"/"+k)
			if e != nil || n != 1 {
				t.Fatalf("%s got %d: %v", k, n, e)
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}

	second := strings.Replace(metric, "000002/", "000003/", 1)
	third := strings.Replace(metric, "000002/", "000004/", 1)
	post(second+"attempt", a, nil, 204)
	post(second+"ice", a, map[string]string{"reason": "hostMap"}, 204)
	post(third+"attempt", a, nil, 204)
	row := g.routes.dashboard(true)["relays"].([]relayRow)[0]
	if row.Stage != "unknown" || row.Previous != "ice_hostMap" || row.PreviousAt == 0 {
		t.Fatal(row)
	}
	post(third+"ice", a, map[string]string{"reason": "notAllowed"}, 204)
	row = g.routes.dashboard(true)["relays"].([]relayRow)[0]
	if row.Stage != "ice" || row.Previous != "" {
		t.Fatal(row)
	}
	g.flushRoute()
	if err := g.biz.db.View(func(tx *bolt.Tx) error {
		for k, want := range map[string]int{"attempt": 3, "viewers": 1, "firstDirect": 1, "everDirect": 1, "ice": 1, "ice_hostMap": 1, "signal": 0} {
			n, e := counter(tx, "/transport/"+routeDay()+"/"+k)
			if e != nil || n != want {
				t.Fatalf("%s got %d want %d", k, n, want)
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	check(token, id, "active", 200)
	check(token, "00000000-0000-4000-8000-000000000002", "", 403)
	check("", id, "", 401)
	post("devices/"+id+"/call", token, nil, 403)
	post("devices/00000000-0000-4000-8000-000000000002/reply", token, nil, 403)
	body["secret"] = pair["claim"]
	post("enroll/claim", token, body, 401)
	post("commerce/unlink", token, map[string]string{"device": "00000000-0000-4000-8000-000000000002"}, 403)
	post("commerce/unlink", token, body, 204)
	post("commerce/unlink", token, body, 204)
	post("devices/"+id+"/pull", token, nil, 403)
	post("devices/"+id+"/call", a, nil, 403)
	post("enroll/claim", a, body, 410)
	checkRevoked := func(credential string, want int, count int) {
		req := httptest.NewRequest("POST", "/v1/commerce/revoked", bytes.NewBufferString(`["`+id+`"]`))
		req.Header.Set("Authorization", "Bearer "+credential)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		var ids []string
		if w.Code != want || (want == 200 && (json.Unmarshal(w.Body.Bytes(), &ids) != nil || len(ids) != count)) {
			t.Fatal("revocation sync", w.Code)
		}
	}
	checkRevoked(a, 200, 1)
	check(token, id, "revoked", 200)
	check(a, id, "revoked", 200)
	checkRevoked(b, 200, 0)
	checkRevoked(token, 403, 0)
	newPair := post("enroll/start", "", map[string]string{"device": id}, 200)
	post("enroll/claim", a, map[string]string{"device": id, "secret": newPair["claim"]}, 204)
	post("commerce/unlink", token, body, 403)
	checkRevoked(a, 200, 0)
	check(token, id, "revoked", 200)
	fresh := post("enroll/poll", "", map[string]string{"device": id, "secret": newPair["poll"]}, 200)["token"]
	check(fresh, id, "active", 200)
	g.grants[sha256.Sum256([]byte(pair["poll"]))].Expires = time.Now().Add(-time.Second)
	post("enroll/claim", a, body, 410)
}

func TestOfflineHostFast504(t *testing.T) {
	var clockMu sync.Mutex
	now := time.Date(2026, 12, 23, 0, 0, 0, 0, time.UTC)
	getNow := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return now
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		now = now.Add(d)
		clockMu.Unlock()
	}

	g := &gateway{
		dir:      t.TempDir(),
		signing:  random(32),
		lanes:    map[string]*lane{},
		attempts: map[string][]time.Time{},
		polls:    make(chan struct{}, 16),
		requests: make(chan struct{}, 16),
		auth:     make(chan struct{}, 2),
		clock:    getNow,
	}
	salt := random(16)
	cred, _ := json.Marshal(credential{Salt: salt, Hash: derive("test password", salt)})
	if err := os.WriteFile(filepath.Join(g.dir, "user-alpha"), cred, 0600); err != nil {
		t.Fatal(err)
	}
	handler := g.handler()
	loginBody, _ := json.Marshal(map[string]string{"username": "alpha", "password": "test password"})
	loginReq := httptest.NewRequest("POST", "/v1/login", bytes.NewReader(loginBody))
	loginRec := httptest.NewRecorder()
	handler.ServeHTTP(loginRec, loginReq)
	if loginRec.Code != 200 {
		t.Fatalf("login failed: %d", loginRec.Code)
	}
	var loginResp map[string]string
	if err := json.Unmarshal(loginRec.Body.Bytes(), &loginResp); err != nil {
		t.Fatal(err)
	}
	token := loginResp["token"]
	deviceID := "11111111-1111-4111-8111-111111111111"

	callWithTimeout := func(reqID string, wait time.Duration) (int, time.Duration) {
		ctx, cancel := context.WithTimeout(context.Background(), wait)
		defer cancel()
		raw, _ := json.Marshal(envelope{ID: reqID, Data: "opaque"})
		req := httptest.NewRequest("POST", "/v1/devices/"+deviceID+"/call", bytes.NewReader(raw)).WithContext(ctx)
		req.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		start := time.Now()
		handler.ServeHTTP(rec, req)
		return rec.Code, time.Since(start)
	}

	// 1. Cold start (host never seen): must wait rather than fast-failing.
	code, elapsed := callWithTimeout("22222222-2222-4222-8222-222222222221", 120*time.Millisecond)
	if code != 504 {
		t.Fatalf("cold start expected 504 on caller deadline, got %d", code)
	}
	if elapsed < 80*time.Millisecond {
		t.Fatalf("cold start fast-failed unexpectedly in %v", elapsed)
	}

	// 2. Host comes online via /pull, then exits cleanly.
	pullCtx, pullCancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	pullReq := httptest.NewRequest("POST", "/v1/devices/"+deviceID+"/pull", nil).WithContext(pullCtx)
	pullReq.Header.Set("Authorization", "Bearer "+token)
	pullRec := httptest.NewRecorder()
	handler.ServeHTTP(pullRec, pullReq)
	pullCancel()
	if pullRec.Code != 204 {
		t.Fatalf("idle pull expected 204, got %d", pullRec.Code)
	}

	// 3. Within the 18s grace window, /call still waits.
	advance(10 * time.Second)
	code, elapsed = callWithTimeout("22222222-2222-4222-8222-222222222222", 100*time.Millisecond)
	if code != 504 || elapsed < 60*time.Millisecond {
		t.Fatalf("within grace window expected normal wait 504, got code=%d elapsed=%v", code, elapsed)
	}

	// 4. Past 18s with 0 active pulls: /call fast-fails immediately with 504.
	advance(10 * time.Second)
	code, elapsed = callWithTimeout("22222222-2222-4222-8222-222222222223", 2*time.Second)
	if code != 504 {
		t.Fatalf("offline host expected fast 504, got %d", code)
	}
	if elapsed >= 250*time.Millisecond {
		t.Fatalf("offline host did not fast-fail: elapsed=%v", elapsed)
	}

	// 5. Host reconnects with an active /pull: /call succeeds immediately.
	activePullCtx, activePullCancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer activePullCancel()
	pullStarted := make(chan struct{})
	pullDone := make(chan int, 1)
	go func() {
		req := httptest.NewRequest("POST", "/v1/devices/"+deviceID+"/pull", nil).WithContext(activePullCtx)
		req.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		close(pullStarted)
		handler.ServeHTTP(rec, req)
		pullDone <- rec.Code
	}()
	<-pullStarted
	deadline := time.Now().Add(time.Second)
	for g.isHostConfirmedOffline("alpha/"+deviceID) && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if g.isHostConfirmedOffline("alpha/" + deviceID) {
		t.Fatal("host remained marked offline while /pull is active")
	}

	reqID := "22222222-2222-4222-8222-222222222224"
	callDone := make(chan int, 1)
	go func() {
		c, _ := callWithTimeout(reqID, 2*time.Second)
		callDone <- c
	}()
	if got := <-pullDone; got != 200 {
		t.Fatalf("reconnected pull expected 200, got %d", got)
	}
	replyRaw, _ := json.Marshal(envelope{ID: reqID, Data: "reply-ok"})
	replyReq := httptest.NewRequest("POST", "/v1/devices/"+deviceID+"/reply", bytes.NewReader(replyRaw))
	replyReq.Header.Set("Authorization", "Bearer "+token)
	replyRec := httptest.NewRecorder()
	handler.ServeHTTP(replyRec, replyReq)
	if replyRec.Code != 204 {
		t.Fatalf("reply expected 204, got %d", replyRec.Code)
	}
	if got := <-callDone; got != 200 {
		t.Fatalf("call after host reconnect expected 200, got %d", got)
	}

	// 6. Stale offline entries older than hostPullHistoryTTL are pruned once map reaches threshold.
	g.mu.Lock()
	staleAt := getNow().Add(-(hostPullHistoryTTL + time.Minute))
	for i := 0; i < hostPullHistoryPruneAt; i++ {
		g.hostLastPullAt[fmt.Sprintf("stale/%d", i)] = staleAt
	}
	g.mu.Unlock()
	g.beginHostPull("alpha/prune-trigger")
	g.endHostPull("alpha/prune-trigger")
	g.mu.Lock()
	remaining := len(g.hostLastPullAt)
	g.mu.Unlock()
	if remaining >= hostPullHistoryPruneAt {
		t.Fatalf("expected stale pull history to be pruned, remaining=%d", remaining)
	}
}

func TestExpiredPullHistoryDoesNotRejectFirstCall(t *testing.T) {
	now := time.Now()
	g := gateway{clock: func() time.Time { return now }, hostLastPullAt: map[string]time.Time{"expired": now.Add(-hostPullHistoryTTL - time.Second)}}
	if g.isHostConfirmedOffline("expired") || len(g.hostLastPullAt) != 0 {
		t.Fatal("expired history must be forgotten even below the pruning threshold")
	}
}
