package main

import (
	bolt "go.etcd.io/bbolt"
	"strings"
	"time"
)

// Integrate only adjacent observations. The preceding route owns the interval.
// A lease during ICE/media startup is not evidence that direct video took over.
type watchPoint struct {
	at     time.Time
	direct bool
}

func (g *gateway) watchSample(user, device string, direct, lease bool, now time.Time) {
	g.watchEvent(user, device, direct, lease, time.Time{}, now)
}
func (g *gateway) watchRelay(user, device string, start, now time.Time) {
	g.watchEvent(user, device, false, false, start, now)
}
func (g *gateway) watchEvent(user, device string, direct, lease bool, start, now time.Time) {
	if g.biz == nil || user == "" || device == "" {
		return
	}
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	if m.watch == nil {
		m.watch = make(map[string]watchPoint)
	}
	k := user + "/" + device
	last, exists := m.watch[k]
	if !exists && len(m.watch) >= 10000 {
		for id, p := range m.watch {
			if now.Sub(p.at) > 16*time.Second {
				delete(m.watch, id)
			}
		}
		if len(m.watch) >= 10000 {
			return
		}
	}
	if last.direct && !start.IsZero() && start.Before(last.at) {
		return
	}
	gap := now.Sub(last.at)
	if exists && gap <= 0 {
		return
	}
	if lease && (!exists || !last.direct) {
		return
	}
	m.watch[k] = watchPoint{now, direct}
	if !exists || gap > 16*time.Second {
		return
	}
	day := bizDate(now).Format(time.DateOnly)
	since := last.at
	midnight := bizDate(now).Add(-8 * time.Hour)
	if since.Before(midnight) {
		g.addWatchLocked(user, bizDate(since).Format(time.DateOnly), last.direct, midnight.Sub(since), false)
		since = midnight
	}
	g.addWatchLocked(user, day, last.direct, now.Sub(since), direct && !last.direct)
}
func (g *gateway) watchKey(day, user string) string {
	return strings.Replace(g.probeKey(day, "watch/"+user), "/probe/", "/watch/", 1)
}
func (g *gateway) addWatchLocked(user, day string, direct bool, d time.Duration, recovered bool) {
	m := &g.routes
	if m.usage == nil {
		m.usage = map[string]relayTotals{}
	}
	key := g.watchKey(day, user)
	a := m.usage[key]
	n := d.Microseconds()
	if direct {
		a.DirectUs += n
		g.countLocked(day+"/watchDirectUs", int(n))
	} else {
		a.RelayUs += n
		g.countLocked(day+"/watchRelayUs", int(n))
	}
	if recovered {
		a.Switches++
		g.countLocked(day+"/watchSwitches", 1)
	}
	m.usage[key] = a
}
func (g *gateway) weekWatch(tx *bolt.Tx, user string) (relayTotals, error) {
	var total relayTotals
	today := bizDate(time.Now())
	for i := 0; i < 7; i++ {
		var v relayTotals
		if e := load(tx, "counts", g.watchKey(today.AddDate(0, 0, -i).Format(time.DateOnly), user), &v); e != nil {
			return total, e
		}
		total.merge(v)
	}
	return total, nil
}

// countOpening has already deduplicated the event, including repeated batches.
func (g *gateway) watchOpeningLocked(user, day, network, event string) {
	m := &g.routes
	if m.usage == nil {
		m.usage = map[string]relayTotals{}
	}
	k := g.watchKey(day, user)
	a := m.usage[k]
	switch event {
	case "start":
		a.Opens++
		if network == "cell" {
			a.Cell++
		} else if network == "wifi" {
			a.Wifi++
		}
	case "first":
		a.FirstHits++
		if network == "cell" {
			a.CellFirst++
		} else if network == "wifi" {
			a.WifiFirst++
		}
	case "relayFirst":
		a.RelayFirst++
	case "promoted":
		a.Promoted++
	case "retry":
		a.Retries++
	}
	m.usage[k] = a
}
