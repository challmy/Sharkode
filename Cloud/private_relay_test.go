package main

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"fmt"
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestPrivateRelayLifecycle(t *testing.T) {
	f := mailSetup(t)
	g := f.g
	const id = "00000000-0000-4000-8000-000000000001"
	const root = "/v1/private-relay/"
	const base = root + id + "/"
	account := func(user string) (string, string) {
		c := credential{Salt: random(16), Hash: random(32)}
		if e := publishCredential(g.dir, user, c, false); e != nil {
			t.Fatal(e)
		}
		host := g.issue(user, c, "dev."+id+".test", time.Hour)
		if e := g.biz.db.Update(func(tx *bolt.Tx) error {
			return save(tx, "devices", user+"/"+id, deviceBinding{Fingerprint: fingerprint(host)})
		}); e != nil {
			t.Fatal(e)
		}
		return g.issue(user, c, "mobile", time.Hour), host
	}
	phone, pc := account("fixture")
	other, otherPC := account("second")
	call := func(path, token, body string, status int) string {
		r := httptest.NewRequest("POST", path, strings.NewReader(body))
		r.RemoteAddr = "8.8.8.8:3456"
		if token != "" {
			r.Header.Set("Authorization", "Bearer "+token)
		}
		r.Header.Set("X-Sharkode-Meter", "1")
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, r)
		if w.Code != status {
			t.Fatalf("%s got %d want %d", path, w.Code, status)
		}
		return w.Body.String()
	}
	enroll := func() (string, string) {
		var data struct{ Code, Secret string }
		if json.Unmarshal([]byte(call(root+"enroll", "", `{"port":3478}`, 200)), &data) != nil || len(data.Code) != 24 || len(data.Secret) < 32 {
			t.Fatal("bad enrollment")
		}
		return data.Code, data.Secret
	}
	code, secret := enroll()
	claim := fmt.Sprintf(`{"code":"%s"}`, code)
	result := call(base+"claim", phone, claim, 200)
	var cfg struct {
		Settings privateSettings
		Limit    int
	}
	if json.Unmarshal([]byte(result), &cfg) != nil || cfg.Settings.Selected == "" || cfg.Limit != 1 || strings.Contains(result, secret) {
		t.Fatal("settings")
	}
	call(base+"claim", other, claim, 410)
	node := fmt.Sprintf(`{"id":"%s"}`, cfg.Settings.Selected)
	call(base+"host", otherPC, node, 403)
	call(base+"host", phone, node, 403)
	call(base+"ticket", pc, "{}", 403)
	call(base+"ticket", other, "{}", 403)
	call(base+"select", phone, node, 409)
	for _, out := range []string{call(base+"ticket", phone, "{}", 200), call(base+"host", pc, node, 200)} {
		var ticket struct{ Username, Credential string }
		if json.Unmarshal([]byte(out), &ticket) != nil || strings.Contains(out, secret) {
			t.Fatal("bad ticket")
		}
		mac := hmac.New(sha1.New, []byte(secret))
		mac.Write([]byte(ticket.Username))
		if ticket.Credential != base64.StdEncoding.EncodeToString(mac.Sum(nil)) {
			t.Fatal("credential")
		}
	}
	check := func(mode string, allowed bool) {
		a, ok := g.checkRelay(httptest.NewRecorder(), "fixture", true)
		if ok != allowed || a.privateRoute != mode {
			t.Fatal(a, ok)
		}
		if _, ok := g.checkRelay(httptest.NewRecorder(), "fixture", false); !ok {
			t.Fatal("signaling blocked")
		}
	}
	check("auto", false)
	call(base+"select", phone, fmt.Sprintf(`{"revision":1,"id":"%s","mode":"first","official":true}`, cfg.Settings.Selected), 200)
	check("first+official", true)
	var cfgPolicy struct{ Policy policy }
	if err := json.Unmarshal([]byte(mailRequest(t, f.admin, "GET", "/api/configuration", nil, 200)), &cfgPolicy); err != nil {
		t.Fatal(err)
	}
	update := func(priv, official string, limits ...int) {
		next := cfgPolicy.Policy
		if len(limits) > 0 {
			next.PrivateRelayFree, next.PrivateRelayPro = limits[0], limits[1]
		}
		next.PrivateRelayMode = priv
		next.RelayMode = official
		mailRequest(t, f.admin, "POST", "/api/policy", struct {
			policy
			Previous policy
		}{next, cfgPolicy.Policy}, 204)
		cfgPolicy.Policy = next
	}
	update("", "off")
	check("first+official", false)
	call(base+"ticket", phone, "{}", 200)
	update("off", "")
	call(base+"ticket", phone, "{}", 403)
	call(base+"host", pc, node, 403)
	update("pro", "")
	call(base+"ticket", phone, "{}", 403)
	update("", "")
	const event = "/v1/routes/" + id + "/" + id + "/"
	call(event+"attempt", phone, "{}", 204)
	call(event+"private", phone, "{}", 204)
	call(event+"private", phone, "{}", 204)
	g.routes.Lock()
	count := g.routes.pending[routeDay()+"/private"]
	g.routes.Unlock()
	if count != 1 || g.routes.live.snapshot()["private"] != 1 {
		t.Fatal("private route event", count)
	}
	g.flushRoute()
	call(base+"select", phone, fmt.Sprintf(`{"revision":2,"id":"%s","mode":"only","official":true}`, cfg.Settings.Selected), 200)
	check("only", false)
	code, _ = enroll()
	call(base+"claim", phone, fmt.Sprintf(`{"revision":3,"code":"%s"}`, code), 403)
	g.private.codes[code] = privateEnrollment{expires: time.Now().Add(-time.Second)}
	call(base+"claim", other, fmt.Sprintf(`{"code":"%s"}`, code), 410)
	call(base+"remove", phone, fmt.Sprintf(`{"revision":3,"id":"%s"}`, cfg.Settings.Selected), 200)
	check("", true)
	call(base+"ticket", phone, "{}", 403)
	grant := func(pro bool) {
		if err := g.biz.db.Update(func(tx *bolt.Tx) error { return save(tx, "accounts", "fixture", customer{GiftPermanent: pro}) }); err != nil {
			t.Fatal(err)
		}
	}
	list := func(limit, count int) privateSettings {
		var reply struct {
			Settings privateSettings
			Limit    int
		}
		raw := call(base+"list", phone, "{}", 200)
		if err := json.Unmarshal([]byte(raw), &reply); err != nil || reply.Limit != limit || len(reply.Settings.Nodes) != count {
			t.Fatalf("want %d/%d got %s", limit, count, raw)
		}
		return reply.Settings
	}
	update("free", "", 2, 4)
	list(2, 0)
	for rev := 4; rev <= 6; rev++ {
		code, _ := enroll()
		status := 200
		if rev == 6 {
			status = 403
		}
		call(base+"claim", phone, fmt.Sprintf(`{"revision":%d,"code":"%s"}`, rev, code), status)
	}
	nodes := list(2, 2)
	pick := fmt.Sprintf(`{"revision":6,"id":"%s","mode":"auto"}`, nodes.Nodes[1].ID)
	call(base+"select", phone, pick, 200)
	grant(true)
	list(0, 2)
	call(base+"ticket", phone, "{}", 403)
	update("pro", "", 1, 4)
	list(4, 2)
	call(base+"ticket", phone, "{}", 200)
	grant(false)
	list(0, 2)
	update("", "", 1, 4)
	list(1, 2)
	call(base+"ticket", phone, "{}", 403)
	call(base+"host", pc, fmt.Sprintf(`{"id":"%s"}`, nodes.Nodes[1].ID), 403)
	call(base+"select", phone, strings.Replace(pick, `"revision":6`, `"revision":7`, 1), 403)
	update("", "", 2, 4)
	call(base+"ticket", phone, "{}", 200)
	for _, n := range []int{-1, 101} {
		bad := cfgPolicy.Policy
		bad.PrivateRelayFree = n
		mailRequest(t, f.admin, "POST", "/api/policy", bad, 400)
	}
	list(2, 2)

}
func TestPrivateMeter(t *testing.T) {
	var live liveRoutes
	live.record("a", "pc", "private")
	live.record("a", "pc", "direct")
	if s := live.snapshot(); s["private"] != 1 || s["direct"] != 0 || s["relay"] != 0 {
		t.Fatal(s)
	}
	live.record("a", "pc", "confirmedDirect")
	if s := live.snapshot(); s["private"] != 0 || s["direct"] != 1 {
		t.Fatal(s)
	}
}
