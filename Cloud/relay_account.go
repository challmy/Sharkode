package main

import (
	bolt "go.etcd.io/bbolt"
	"time"
)

// Same daily, short-lived pseudonymous keys and cleanup as route probes.
type relayTotals struct {
	Opens, FirstHits, Wifi, WifiFirst, Cell, CellFirst, RelayFirst, Promoted, Retries int
	FailureAt                                                                         int64
	Failure                                                                           string
	DirectUs, RelayUs, Switches                                                       int64
	Bytes                                                                             int64
	Micros                                                                            int64
	LastInput                                                                         int64
}

func (t *relayTotals) merge(v relayTotals) {
	t.Opens += v.Opens
	t.FirstHits += v.FirstHits
	t.Wifi += v.Wifi
	t.WifiFirst += v.WifiFirst
	t.Cell += v.Cell
	t.CellFirst += v.CellFirst
	t.RelayFirst += v.RelayFirst
	t.Promoted += v.Promoted
	t.Retries += v.Retries
	if v.FailureAt > t.FailureAt {
		t.FailureAt = v.FailureAt
		t.Failure = v.Failure
	}
	t.DirectUs += v.DirectUs
	t.RelayUs += v.RelayUs
	t.Switches += v.Switches
	t.Bytes += v.Bytes
	t.Micros += v.Micros
	t.LastInput = max(t.LastInput, v.LastInput)
}
func (g *gateway) relayTotals(tx *bolt.Tx, user string) (*relayTotals, error) {
	var t relayTotals
	err := load(tx, "counts", g.probeKey(routeDay(), "usage/"+user), &t)
	return &t, err
}

type deliverySpan struct{ start, end time.Time }

// Only the last 16 seconds can overlap a future confirmed delivery interval.
// Ordered, disjoint intervals allow two screens to report in alternating order.
func (m *routeMeter) extendRelay(user string, start, end time.Time) int64 {
	spans := m.relaySpans[user]
	fresh := end.Sub(start)
	keep := spans[:0]
	for _, s := range spans {
		if end.Sub(s.end) > 16*time.Second {
			continue
		}
		if s.end.Before(start) || s.start.After(end) {
			keep = append(keep, s)
			continue
		}
		fresh -= s.end.Sub(s.start)
		if s.start.Before(start) {
			fresh += start.Sub(s.start)
			start = s.start
		}
		if s.end.After(end) {
			fresh += s.end.Sub(end)
			end = s.end
		}
	}
	m.relaySpans[user] = append(keep, deliverySpan{start, end})
	return fresh.Microseconds()
}

func (g *gateway) tallyRelay(user, device string, n int64, input bool, now time.Time) {
	if g.biz == nil || (!input && n <= 0) {
		return
	}
	day := now.UTC().Add(8 * time.Hour).Format(time.DateOnly)
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	if day != m.usageDay {
		if day < m.usageDay {
			return
		}
		m.usageDay = day
		m.relaySpans = make(map[string][]deliverySpan)
		m.recentRelay = make(map[string]time.Time)
	}
	k := user + "/" + device
	previous := m.recentRelay[k]
	if input && (previous.IsZero() || now.Sub(previous) > 16*time.Second) {
		return
	}
	if previous.IsZero() && len(m.recentRelay) >= 40000 {
		return
	}
	key := g.probeKey(day, "usage/"+user)
	if m.usage == nil {
		m.usage = make(map[string]relayTotals)
	}
	t := m.usage[key]
	if input {
		t.LastInput = now.Unix()
	} else {
		t.Bytes += n
		if now.After(previous) {
			if !previous.IsZero() && now.Sub(previous) <= 16*time.Second {
				t.Micros += m.extendRelay(user, previous, now)
			}
			m.recentRelay[k] = now
		}
	}
	m.usage[key] = t
	if m.timer == nil {
		m.timer = time.AfterFunc(time.Second, g.flushRoute)
	}
}
