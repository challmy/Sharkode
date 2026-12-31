package main

import (
	bolt "go.etcd.io/bbolt"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestOpenAccounting(t *testing.T) {
	b, e := openBusiness(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{biz: b}
	deliver := func(input string) int {
		r := httptest.NewRequest("POST", "/", strings.NewReader(input))
		w := httptest.NewRecorder()
		g.openingEvent(w, r, "test", "00000000-0000-4000-8000-000000000001")
		return w.Code
	}
	body := `{"OS":"ios","Build":279,"Desktop":279,"Host":"macos","Kind":"open","Quality":"auto","Network":"wifi","Points":[{"Event":"attempt","Attempt":1},{"Event":"attempt","Attempt":2},{"Event":"visible","Attempt":2,"Ms":1280}]}`
	for _, bad := range []string{strings.Replace(body, "wifi", "raw-address", 1), strings.Replace(body, "1280", "-1", 1), strings.Replace(body, "visible", "secret", 1)} {
		if deliver(bad) != 400 {
			t.Fatal("validation")
		}
	}
	for i := 0; i < 2; i++ {
		if deliver(body) != 204 {
			t.Fatal("valid report rejected")
		}
	}
	g.flushRoute()
	if e = b.db.View(func(tx *bolt.Tx) error {
		groups, e := readOpenings(tx, bizDate(time.Now()).Format(time.DateOnly))
		s := groups["ios.279.macos.279.wifi.auto.cold.open"]
		if len(groups) != 1 || s["start"] != 1 || s["attempt"] != 2 || s["first"] != 0 || s["ms1500"] != 1 || s["visible"] != 1 {
			t.Fatalf("counts %v", groups)
		}
		return e
	}); e != nil {
		t.Fatal(e)
	}
}

func TestRelayDeliveryCounter(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{biz: b}
	var usage relayUsage
	now := time.Now()
	day := "2026-12-16"
	for _, d := range []int{0, 2, 30, 34} {
		g.recordDelivery(&usage, "fixture", day, 500, now.Add(time.Duration(d)*time.Second), nil)
	}
	g.recordDelivery(&usage, "fixture", "2026-12-17", 222, now.Add(35*time.Second), nil)
	g.flushRoute()
	if err = b.db.View(func(tx *bolt.Tx) error {
		for k, want := range map[string]int{day + "/relayDownBytes": 2000, day + "/relayDeliveryUs": 6000000, day + "/relayStarts": 1, "2026-12-17/relayDeliveryUs": 0} {
			n, e := counter(tx, "/transport/"+k)
			if e != nil || n != want {
				t.Fatalf("%s=%d want %d %v", k, n, want, e)
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}

func TestFirstViewerPerDayAndCumulativeDelivery(t *testing.T) {
	b, e := openBusiness(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	now := time.Now()
	base := openingReport{OS: "ipad", Build: 279, Host: "macos", Desktop: 279, Kind: "open", Network: "wifi", Quality: "auto", Attempt: 1}
	put := func(key, user, event string, ms int) {
		r := base
		r.Event = event
		r.Ms = ms
		if !g.countOpening(key, user, r, now) {
			t.Fatal("unexpected capacity limit")
		}
	}
	// A completion which raced the first batch must not consume the retry.
	put("1", "user", "complete30", 30100)
	for _, k := range []string{"1", "1", "2"} {
		put(k, "user", "attempt", 0)
		put(k, "user", "visible", 100)
		put(k, "user", "complete30", 30100)
	}
	put("3", "other", "attempt", 0)
	put("3", "other", "relayVisible", 100)
	put("3", "other", "visible", 200)
	put("3", "other", "complete30", 1000)
	put("4", "other", "visible", 100)
	g.flushRoute()
	if e = b.db.View(func(tx *bolt.Tx) error {
		groups, err := readOpenings(tx, bizDate(now).Format(time.DateOnly))
		r := groups[base.group()]
		for k, want := range map[string]int{"users": 2, "firstUsers": 1, "start": 4, "first": 3, "shown": 4, "complete30": 2, "ms100": 4} {
			if r[k] != want {
				t.Fatalf("%s got %d want %d", k, r[k], want)
			}
		}
		return err
	}); e != nil {
		t.Fatal(e)
	}
}
func TestOpeningRouteTransition(t *testing.T) {
	b, e := openBusiness(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	for i, points := range []string{
		`[{"Event":"visible","Ms":740,"Attempt":1},{"Event":"relayVisible","Ms":200},{"Event":"freeze","Ms":2000},{"Event":"freeze","Ms":3000},{"Event":"complete30","Ms":30200}]`,
		`[{"Event":"visible","Ms":150,"Attempt":2},{"Event":"relayVisible","Ms":190}]`,
		`[{"Event":"relayVisible","Ms":520}]`,
	} {
		body := `{"OS":"ios","Build":280,"Host":"windows","Desktop":279,"Quality":"original","Kind":"resume","Network":"cell","Points":` + points + "}"
		for range 3 {
			r := httptest.NewRequest("POST", "/", strings.NewReader(body))
			w := httptest.NewRecorder()
			g.openingEvent(w, r, "test", "00000000-0000-4000-8000-00000000000"+string(rune('1'+i)))
			if w.Code != 204 {
				t.Fatal(w.Code)
			}
		}
	}
	g.flushRoute()
	if err := b.db.View(func(tx *bolt.Tx) error {
		groups, e := readOpenings(tx, bizDate(time.Now()).Format(time.DateOnly))
		counts := groups["ios.280.windows.279.cell.original.cold.resume"]
		for name, want := range map[string]int{"shown": 3, "first": 0, "relayFirst": 2, "directFirst": 1, "promoted": 1, "promotedMs750": 1, "freeze": 1, "gapEvents": 2, "complete30": 1} {
			if counts[name] != want {
				t.Errorf("%s: got %d want %d", name, counts[name], want)
			}
		}
		return e
	}); err != nil {
		t.Fatal(err)
	}
}

func TestDirectObservationWindow(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	const shown = `{"Event":"visible","Ms":500,"Attempt":1}`
	// Two confirmed reconnects, two completed windows, two unknown
	// outcomes, and a relay-first opening that subsequently went direct.
	for i, points := range []string{
		shown + `,{"Event":"complete30","Ms":30600},{"Event":"reconnect","Ms":30500}`,
		shown + `,{"Event":"reconnect","Ms":900}`,
		shown + `,{"Event":"complete30","Ms":30500}`,
		shown,
		shown + `,{"Event":"reconnect","Ms":30501},{"Event":"complete30","Ms":30399}`,
		shown + `,{"Event":"complete30","Ms":32500},{"Event":"reconnect","Ms":32500}`,
		shown + `,{"Event":"relayVisible","Ms":100},{"Event":"reconnect","Ms":1300},{"Event":"complete30","Ms":30100}`,
	} {
		send := func(snapshot string) {
			body := `{"OS":"android","Build":283,"Host":"windows","Desktop":280,"Quality":"original","Kind":"open","Network":"cell","Points":[` + snapshot + "]}"
			r := httptest.NewRequest("POST", "/", strings.NewReader(body))
			w := httptest.NewRecorder()
			g.openingEvent(w, r, "test", "00000000-0000-4000-8000-00000000000"+string(rune('1'+i)))
			if w.Code != 204 {
				t.Fatal(i, w.Code)
			}
		}
		if i == 0 {
			send(shown + `,{"Event":"complete30","Ms":30600}`)
		}
		send(points)
		g.flushRoute()
		send(points)
		send(shown)
	}
	g.flushRoute()
	if err := b.db.View(func(tx *bolt.Tx) error {
		groups, err := readOpenings(tx, bizDate(time.Now()).Format(time.DateOnly))
		c := groups["android.283.windows.280.cell.original.cold.open"]
		for k, want := range map[string]int{"directObservation": 6, "observed30": 4, "interrupted30": 2, "reconnect": 3, "complete30": 4, "relayFirst": 1, "shown": 7} {
			if c[k] != want {
				t.Errorf("%s got %d want %d", k, c[k], want)
			}
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

func TestOpeningFinalOutcome(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	for i, points := range []string{
		`{"Event":"visible","Ms":100},{"Event":"outcome","Ms":100}`,
		`{"Event":"outcome","Ms":32001},{"Event":"relayVisible","Ms":32000},{"Event":"timeout","Ms":30000},{"Event":"visible","Ms":33000}`,
		`{"Event":"signal"},{"Event":"pair"},{"Event":"timeout"},{"Event":"outcome"}`,
		`{"Event":"cancel"},{"Event":"outcome"}`,
		`{"Event":"timeout"},{"Event":"renderUnknown"},{"Event":"outcome"}`,
		`{"Event":"denied"},{"Event":"outcome"}`,
		`{"Event":"decodeError"},{"Event":"outcome"}`,
		`{"Event":"timeout"}`,
		`{"Event":"relayVisible"}`,
		`{"Event":"captureError"},{"Event":"outcome"}`,
		`{"Event":"captureError"},{"Event":"visible"},{"Event":"outcome"}`,
	} {
		body := `{"OS":"android","Build":300,"Host":"windows","Desktop":296,"Quality":"auto","Kind":"open","Network":"cell","Points":[` + points + `]}`
		for range 2 {
			w := httptest.NewRecorder()
			req := httptest.NewRequest("POST", "/", strings.NewReader(body))
			req.SetPathValue("device", "00000000-0000-4000-8000-000000000000")
			g.openingEvent(w, req, "test", "00000000-0000-4000-8000-00000000000"+"123456789ab"[i:i+1])
			if w.Code != 204 {
				t.Fatal(w.Code)
			}
		}
	}
	if rows := g.routes.dashboard(true)["failures"].([]relayRow); len(rows) != 3 {
		t.Fatalf("expected timeout, decode and capture failures only: %+v", rows)
	}
	g.flushRoute()
	if err := b.db.View(func(tx *bolt.Tx) error {
		groups, e := readOpenings(tx, bizDate(time.Now()).Format(time.DateOnly))
		got := groups["android.300.windows.296.cell.auto.cold.open"]
		for k, want := range map[string]int{"start": 11, "outcome": 9, "outShown": 3, "outCapture": 1, "outRecovered": 1, "outTimeout": 1, "timeoutAfterPair": 1, "outCancel": 1, "outUnknown": 1, "outDenied": 1, "outDecode": 1} {
			if got[k] != want {
				t.Errorf("%s=%d want %d", k, got[k], want)
			}
		}
		return e
	}); err != nil {
		t.Fatal(err)
	}
}

func TestOpenSlotsFollowFirstReportAcrossMidnight(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	at := time.Date(2026, 12, 17, 15, 59, 59, 0, time.UTC)
	emit := func(key, kind, event string, ms int) {
		r := openingReport{OS: "android", Host: "windows", Network: "wifi", Quality: "auto", Kind: kind, Event: event, Attempt: 1, Ms: ms}
		if !g.countOpening(key, "user", r, at.Add(time.Duration(ms)*time.Millisecond)) {
			t.Fatal("report rejected")
		}
	}
	for _, kind := range []string{"open", "switch", "resume"} {
		emit(kind, kind, "attempt", 0)
		emit(kind, kind, "relayVisible", 800)
		emit(kind, kind, "visible", 1500)
		emit(kind, kind, "visible", 1500)
	}
	emit("other", "open", "visible", 1900)
	g.flushRoute()
	if err := b.db.View(func(tx *bolt.Tx) error {
		prev, err := readTransportGroups(tx, "2026-12-17", "open15")
		if err != nil {
			return err
		}
		curr, err := readTransportGroups(tx, "2026-12-18", "open15")
		if err != nil {
			return err
		}
		a, z := prev["23:45"], curr["00:00"]
		if len(prev) != 1 || len(curr) != 1 || a["start"] != 1 || a["relayFirst"] != 1 || a["directFirst"] != 0 || a["promoted"] != 1 || z["start"] != 1 || z["first"] != 1 || z["directFirst"] != 1 || z["promoted"] != 0 {
			t.Fatalf("slots %v %v", prev, curr)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}

func TestRelayRecoveryNeedsNewDirectPicture(t *testing.T) {
	b, err := openBusiness(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer b.db.Close()
	g := gateway{biz: b}
	r := openingReport{device: "mac", Kind: "open", Network: "cell", OS: "ios", Host: "macos", Quality: "auto", Attempt: 1}
	send := func(name string) {
		r.Event = name
		if !g.countOpening("session", "account", r, time.Now()) {
			t.Fatal(name)
		}
	}
	live := &g.routes.live
	live.relayIssue("account", "mac", "relay_pro_required")
	send("channel")
	send("relayVisible")
	if live.blocked[0].row.RecoveredAt != 0 {
		t.Fatal("channel or relay is not direct video")
	}
	send("visible")
	if live.blocked[0].row.RecoveredAt == 0 {
		t.Fatal("missed promotion")
	}
	live.relayIssue("account", "mac", "relay_pro_required")
	send("visible")
	if live.blocked[0].row.RecoveredAt != 0 {
		t.Fatal("duplicate report recovered a new issue")
	}
}
