package main

import (
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestRelayOwnerDetails(t *testing.T) {
	dir := t.TempDir()
	b, e := openBusiness(dir)
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{dir: dir, biz: b}
	const u = "test@example.org"
	price := int64(999)
	if e = b.db.Update(func(tx *bolt.Tx) error {
		if err := save(tx, "accounts", u, customer{GiftPermanent: true}); err != nil {
			return err
		}
		return save(tx, "transactions", "tx", sale{Owner: u, SKU: memberSKU, Price: &price})
	}); e != nil {
		t.Fatal(e)
	}
	m := &g.routes
	m.live.observe(u, "desktop", "relay", 123)
	const second = "direct@example.org"
	m.live.record(second, "laptop", "direct")
	m.live.record(second, "desktop", "direct")
	m.live.record(u, "laptop", "direct")
	m.live.record("stale", "computer", "direct")
	sample := m.live.viewers["stale/computer"]
	sample.at = time.Now().Add(-17 * time.Second)
	m.live.viewers["stale/computer"] = sample
	m.lastProbe = map[string]probeSummary{u + "/desktop": {latest: time.Now().Add(-3 * time.Minute), stage: "ice"}}
	r := httptest.NewRequest("GET", "/", nil)
	r.Header.Set("X-Sharkode-Client", "Windows/1.0.12/258")
	r.Header.Set("X-Sharkode-Peer", "yes")
	r.Header.Set("X-Sharkode-Encoder", "cooldown")
	m.live.client(u, "desktop", r, true)
	r.Header.Set("X-Sharkode-Client", "iOS/1.0.12/258")
	m.live.client(u, "desktop", r, false)
	h := g.adminHandler()
	get := func(role, q string) (int, string) {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, withOperator(httptest.NewRequest("GET", "/api/overview/live"+q, nil), operator{Role: role}))
		return w.Code, w.Body.String()
	}
	if code, body := get("support", "?details=1"); code != 403 || strings.Contains(body, u) || strings.Contains(body, second) || strings.Contains(body, "directs") {
		t.Fatal(code, body)
	}
	if code, body := get("owner", ""); code != 200 || strings.Contains(body, u) || strings.Contains(body, second) || strings.Contains(body, "directs") {
		t.Fatal(code, body)
	}
	code, body := get("owner", "?details=1")
	if !strings.Contains(body, `"encoder":"cooldown"`) {
		t.Fatal("missing Windows encoder status")
	}
	var out struct {
		Direct          int
		Directs, Relays []relayRow
	}
	if err := json.Unmarshal([]byte(body), &out); err != nil || out.Direct != 2 || len(out.Directs) != 3 || len(out.Relays) != 1 || out.Directs[0].Account != u || out.Directs[0].Payment != "有实付" || out.Directs[1].Account != second || out.Directs[1].LastSeen == 0 || strings.Contains(body, "stale") {
		t.Fatal(body, err)
	}
	m.live.record(second, "desktop", "relay")
	if _, s := get("owner", "?details=1"); json.Unmarshal([]byte(s), &out) != nil || len(out.Directs) != 2 || len(out.Relays) != 2 {
		t.Fatal(s)
	}
	for _, v := range []string{u, "永久 Pro", "有实付", "Windows 1.0.12 (258)", "iOS 1.0.12 (258)", `"attempts":0`, `"stage":"ice"`, `"attemptAt":`, `"capability":"yes"`} {
		if code != 200 || !strings.Contains(body, v) {
			t.Fatal(code, v, body)
		}
	}
	for _, s := range []sale{{SKU: memberSKU, Price: &price, Offer: 3}, {SKU: memberSKU, Revoked: true, Price: &price}, {SKU: memberSKU, Price: new(int64)}} {
		if paidRelay(s) != "" {
			t.Fatal(s)
		}
	}
	if paidRelay(sale{SKU: memberSKU}) != "金额待核实" {
		t.Fatal("unknown amount")
	}
}

func TestRouteIssueScope(t *testing.T) {
	var m routeMeter
	for range 2 {
		m.live.relayIssue("a", "mac", "relay_pro_required")
	}
	m.live.relayIssue("a", "pc", "relay_disabled")
	if _, ok := m.dashboard(false)["errors"]; ok {
		t.Fatal("private rows")
	}
	d := m.dashboard(true)
	if d["error"] != 1 || len(d["errors"].([]relayRow)) != 2 || d["relay"] != 0 {
		t.Fatal(d)
	}
	for i := range m.live.blocked {
		m.live.blocked[i].row.LastSeen -= 3601
	}
	if m.dashboard(true)["error"] != 0 {
		t.Fatal("expired")
	}
}

func TestIssueRecoveryIsPictureScoped(t *testing.T) {
	var m liveRoutes
	before := time.Now()
	m.relayIssue("a", "mac", "relay_disabled")
	m.issue("a", "mac", "timeoutPair", false)
	m.relayIssue("a", "pc", "roomTimeout")
	m.record("a", "mac", "direct")
	m.directPicture("other", "mac", time.Now())
	m.directPicture("a", "mac", before)
	if m.blocked[0].row.RecoveredAt != 0 {
		t.Fatal("unrelated recovery")
	}
	now := time.Now()
	m.directPicture("a", "mac", now)
	m.directPicture("a", "mac", now.Add(time.Minute))
	if m.blocked[0].row.RecoveredAt != now.Unix() || m.failed[0].row.RecoveredAt != now.Unix() || m.blocked[1].row.RecoveredAt != 0 {
		t.Fatal("wrong first recovery")
	}
	m.relayIssue("a", "mac", "relay_disabled")
	if m.blocked[1].row.RecoveredAt != 0 {
		t.Fatal("new incident inherited recovery")
	}
}
