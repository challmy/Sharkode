package main

import (
	bolt "go.etcd.io/bbolt"
	"testing"
	"time"
)

func TestRouteWatchTakeover(t *testing.T) {
	b, e := openBusiness(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	base, _ := time.Parse(time.RFC3339, routeDay()+"T01:00:00+08:00")
	at := func(i int) time.Time { return base.Add(time.Duration(i) * time.Second) }
	g.watchSample("u", "a", false, false, base)
	g.watchSample("u", "a", true, true, at(3))
	g.watchSample("u", "a", true, false, at(5))
	g.watchRelay("u", "a", at(4), at(6))
	for i := 10; i <= 605; i += 5 {
		g.watchSample("u", "a", true, true, at(i))
	}
	g.watchSample("u", "a", true, true, at(700))
	g.watchSample("u", "b", false, false, at(705))
	g.watchSample("u", "b", true, false, at(725))
	g.flushRoute()
	if e := b.db.View(func(tx *bolt.Tx) error {
		v, e := g.weekWatch(tx, "u")
		if e != nil {
			return e
		}
		if v.DirectUs != 600000000 || v.RelayUs != 5000000 || v.Switches != 1 {
			t.Fatal(v)
		}
		for k, w := range map[string]int{"watchDirectUs": 600000000, "watchRelayUs": 5000000, "watchSwitches": 1} {
			got, e := counter(tx, "/transport/"+routeDay()+"/"+k)
			if e != nil || got != w {
				t.Fatal(k, got, e)
			}
		}
		return nil
	}); e != nil {
		t.Fatal(e)
	}
}

func TestWatchMidnightAndOpening(t *testing.T) {
	b, e := openBusiness(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	defer b.db.Close()
	g := gateway{biz: b, signing: random(32)}
	t0, _ := time.Parse(time.RFC3339, routeDay()+"T00:00:00+08:00")
	g.watchSample("u", "pc", false, false, t0.Add(-3*time.Second))
	g.watchSample("u", "pc", true, false, t0.Add(2*time.Second))
	r := openingReport{Kind: "open", Network: "cell"}
	for range 2 {
		for _, ev := range []string{"relayVisible", "attempt", "visible"} {
			r.Event = ev
			r.Ms = map[string]int{"relayVisible": 200, "attempt": 300, "visible": 800}[ev]
			r.Attempt = 2
			g.countOpening("k", "u", r, t0)
		}
	}
	g.flushRoute()
	if err := b.db.Update(func(tx *bolt.Tx) error {
		v, e := g.weekWatch(tx, "u")
		if e != nil {
			return e
		}
		if v.RelayUs != 5000000 || v.Switches != 1 || v.Opens != 1 || v.Cell != 1 || v.RelayFirst != 1 || v.Promoted != 1 || v.Retries != 1 || v.FirstHits != 0 {
			t.Fatal(v)
		}
		n, e := counter(tx, "/transport/"+routeDay()+"/watchRelayUs")
		if e != nil || n != 2000000 {
			t.Fatal(n, e)
		}
		if e = pruneProbes(tx, t0.AddDate(0, 0, 7)); e != nil {
			return e
		}
		v, e = g.weekWatch(tx, "u")
		if v.RelayUs != 0 || v.Opens != 0 {
			t.Fatal(v)
		}
		return e
	}); err != nil {
		t.Fatal(err)
	}
}
