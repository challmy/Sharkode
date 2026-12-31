package main

import (
	"encoding/json"
	bolt "go.etcd.io/bbolt"
	"net/http"
	"sync"
	"time"
)

type routeSample struct {
	until                  time.Time
	confirmed, privateNode bool
	day                    string
	viewer, failure        string
}
type routeMeter struct {
	watch         map[string]watchPoint
	relaySpans    map[string][]deliverySpan
	usageDay      string
	recentRelay   map[string]time.Time
	usage         map[string]relayTotals
	opens         map[string]openingState
	pruneOpen     time.Time
	openingDay    string
	openingGroups map[string]bool
	live          liveRoutes
	sync.Mutex
	writer    sync.Mutex
	sessions  map[string]routeSample
	lastProbe map[string]probeSummary
	pending   map[string]int
	daily     []dailyProbe
	timer     *time.Timer
}

func routeDay() string { return time.Now().UTC().Add(8 * time.Hour).Format("2006-01-02") }
func (g *gateway) addRoute(k string, n int) {
	if g.biz == nil || n <= 0 {
		return
	}
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	g.countLocked(k, n)
}
func (g *gateway) countLocked(k string, n int) {
	if g.biz == nil {
		return
	}
	m := &g.routes
	if m.pending == nil {
		m.pending = map[string]int{}
	}
	m.pending[k] += n
	if m.timer == nil {
		m.timer = time.AfterFunc(time.Second, g.flushRoute)
	}
}
func (g *gateway) flushRoute() {
	m := &g.routes
	m.writer.Lock()
	defer m.writer.Unlock()
	m.Lock()
	if m.timer != nil {
		m.timer.Stop()
		m.timer = nil
	}
	usage := m.usage
	m.usage = nil
	batch := m.pending
	m.pending = nil
	daily := m.daily
	m.daily = nil
	m.Unlock()
	if len(batch) == 0 && len(usage) == 0 && len(daily) == 0 {
		return
	}
	err := g.biz.db.Update(func(t *bolt.Tx) error {
		for key, delta := range usage {
			var old relayTotals
			if e := load(t, "counts", key, &old); e != nil {
				return e
			}
			old.merge(delta)
			if e := save(t, "counts", key, old); e != nil {
				return e
			}
		}
		for _, p := range daily {
			if err := storeProbe(t, p); err != nil {
				return err
			}
		}
		for k, n := range batch {
			if e := bump(t, "/transport/"+k, n); e != nil {
				return e
			}
		}
		return nil
	})
	if err != nil {
		m.Lock()
		if m.usage == nil {
			m.usage = usage
		} else {
			for key, d := range usage {
				v := m.usage[key]
				v.merge(d)
				m.usage[key] = v
			}
		}
		m.daily = append(daily, m.daily...)
		if m.pending == nil {
			m.pending = batch
		} else {
			for k, n := range batch {
				m.pending[k] += n
			}
		}
		if m.timer == nil && err != bolt.ErrDatabaseNotOpen {
			m.timer = time.AfterFunc(time.Second, g.flushRoute)
		}
		m.Unlock()
	}
}

// Accept only fixed categories. Never store or echo addresses, SDP or arbitrary text.
func iceReason(r *http.Request) string {
	var report struct {
		Reason string `json:"reason"`
	}
	if r.Body != nil && json.NewDecoder(http.MaxBytesReader(nil, r.Body, 128)).Decode(&report) == nil {
		switch report.Reason {
		case "answer", "channel", "family", "dual6", "noMap", "phoneMap", "hostMap", "bothMap":
			return "ice_" + report.Reason
		}
	}
	return "ice"
}

func (g *gateway) routeEvent(w http.ResponseWriter, r *http.Request) {
	u, code := g.authorizeDevice(r, false)
	if code != 200 {
		w.WriteHeader(code)
		return
	}
	id := r.PathValue("session")
	phase := r.PathValue("phase")
	if phase == "interaction" && deviceOK.MatchString(id) {
		g.tallyRelay(u, r.PathValue("device"), 0, true, time.Now())
		w.WriteHeader(204)
		return
	}
	if phase == "experience" {
		g.openingEvent(w, r, u, id)
		return
	}
	failed := phase == "gather" || phase == "signal" || phase == "ice" || phase == "media"
	if !deviceOK.MatchString(id) || (phase != "attempt" && phase != "direct" && phase != "private" && !failed) {
		w.WriteHeader(400)
		return
	}
	if phase == "ice" {
		phase = iceReason(r)
	}
	k := u + "/" + r.PathValue("device") + "/" + id
	m := &g.routes
	m.Lock()
	now := time.Now()
	if m.sessions == nil {
		m.sessions = map[string]routeSample{}
	}
	for k, s := range m.sessions {
		if s.until.Before(now) {
			delete(m.sessions, k)
		}
	}
	s, ok := m.sessions[k]
	add := false
	if phase == "attempt" && !ok {
		if len(m.sessions) >= 4096 {
			m.Unlock()
			w.WriteHeader(429)
			return
		}
		s = routeSample{until: now.Add(time.Minute), day: routeDay(), viewer: u + "/" + r.PathValue("device")}
		m.sessions[k] = s
		add = true
	}
	if phase == "private" {
		if !ok {
			m.Unlock()
			w.WriteHeader(410)
			return
		}
		fresh := !s.confirmed
		if fresh {
			s.confirmed = true
			s.privateNode = true
			m.sessions[k] = s
			if s.failure != "" {
				g.countLocked(s.day+"/"+s.failure, -1)
			}
			g.countLocked(s.day+"/private", 1)
		}
		m.Unlock()
		if fresh {
			m.live.record(u, r.PathValue("device"), "private")
		}
		w.WriteHeader(204)
		return
	}
	if failed {
		if !ok {
			m.Unlock()
			w.WriteHeader(410)
			return
		}
		if !s.confirmed && s.failure == "" {
			s.failure = phase
			if m.usage == nil {
				m.usage = map[string]relayTotals{}
			}
			wk := g.watchKey(s.day, u)
			v := m.usage[wk]
			v.FailureAt = now.Unix()
			v.Failure = phase
			m.usage[wk] = v
			g.countLocked(s.day+"/"+phase, 1)
			m.sessions[k] = s
		}
	}
	if phase == "direct" {
		if !ok {
			m.Unlock()
			w.WriteHeader(410)
			return
		}
		if !s.confirmed {
			s.confirmed = true
			if s.failure != "" {
				g.countLocked(s.day+"/"+s.failure, -1)
			}
			elapsed := now.Sub(s.until.Add(-time.Minute))
			bin := "slow"
			switch {
			case elapsed < time.Second:
				bin = "under1s"
			case elapsed < 3*time.Second:
				bin = "under3s"
			case elapsed < 8*time.Second:
				bin = "under8s"
			}
			g.countLocked(s.day+"/"+bin, 1)
			m.sessions[k] = s
			add = true
		}
	}
	if m.lastProbe == nil {
		m.lastProbe = map[string]probeSummary{}
	}
	at := s.until.Add(-time.Minute)
	previous, existing := m.lastProbe[s.viewer]
	if existing || len(m.lastProbe) < 10000 {
		if !at.Before(previous.latest) {
			previous.latest = at
			previous.stage = "unknown"
		}
		// Late replies may finish the preceding attempt during a new probe.
		if (s.failure != "" || s.confirmed) && !at.Before(previous.resultAt) {
			previous.resultAt = at
			previous.result = s.failure
			if s.privateNode {
				previous.result = "private"
			} else if s.confirmed {
				previous.result = "direct"
			}
			if at.Equal(previous.latest) {
				previous.stage = previous.result
			}
		}
		m.lastProbe[s.viewer] = previous
	}
	if add && g.biz != nil {
		g.markProbe(s.day, u, k, phase == "direct")
		g.countLocked(s.day+"/"+phase, 1)
	}
	m.Unlock()
	if add && phase == "direct" {
		// Older viewers report the first decoded frame but do not tag lease renewals.
		g.watchSample(u, r.PathValue("device"), true, false, time.Now())
		m.live.directPicture(u, r.PathValue("device"), now)
		m.live.record(u, r.PathValue("device"), "confirmedDirect")

	}
	w.WriteHeader(204)
}
func (g *gateway) forward(w http.ResponseWriter, v envelope, a relayAccess, pull bool) int {
	w.Header().Set("Content-Type", "application/json")
	var wire any = v
	if pull && a.denied != "" {
		wire = struct {
			envelope
			Denied string `json:"relayDenied"`
		}{v, a.denied}
	}
	b, e := json.Marshal(wire)
	if e != nil {
		w.WriteHeader(500)
		return 0
	}
	n, _ := w.Write(append(b, '\n'))
	g.recordTraffic("rpc", a.tier, n)
	return n
}
