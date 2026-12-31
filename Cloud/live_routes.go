package main

import (
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type viewerSample struct {
	at                         time.Time
	user, route                string
	since                      time.Time
	bytes, number, still, pull int64
}
type liveRoutes struct {
	failed, blocked []routeIssue
	sync.Mutex
	clients map[string]relayClient
	viewers map[string]viewerSample
	serial  int64
	prior   int64
	at      time.Time
	rate    float64
}

func (m *liveRoutes) record(user, device, route string) {
	m.observe(user, device, route, 0)
}
func (m *liveRoutes) observe(user, device, route string, n int64) {
	m.observeReply(user, device, route, n, "", time.Time{})
}
func (m *liveRoutes) observeReply(user, device, route string, n int64, kind string, started time.Time) {
	if kind == "open" && route == "relay" {
		return
	}
	confirmed := route == "confirmedDirect"
	if confirmed {
		route = "direct"
	}
	if route != "direct" && route != "relay" && route != "private" {
		return
	}
	m.Lock()
	defer m.Unlock()
	if m.viewers == nil {
		m.viewers = make(map[string]viewerSample)
	}
	k := user + "/" + device
	if _, ok := m.viewers[k]; ok || len(m.viewers) < 10000 {
		v := m.viewers[k]
		// Generic peer lease renewals carry no ICE candidate type.
		if !confirmed && route == "direct" && v.route == "private" && time.Since(v.at) < 16*time.Second {
			route = "private"
		}
		// A canceled snapshot can finish writing after direct takeover.
		if route == "relay" && (v.route == "direct" || v.route == "private") && !started.IsZero() && started.Before(v.since) {
			return
		}
		now := time.Now()
		if v.route != route || now.Sub(v.at) > 16*time.Second {
			m.serial++
			v = viewerSample{since: now, user: user, route: route, number: m.serial}
		}
		v.at = now
		switch kind {
		case "still":
			v.still += n
		case "pull":
			v.pull += n
		default:
			v.bytes += n
		}
		m.viewers[k] = v
	}
}

type relayRow struct {
	Week    *relayTotals `json:"week,omitempty"`
	Today   *relayTotals `json:"today,omitempty"`
	Encoder string       `json:"encoder,omitempty"`
	Still   int64        `json:"stillBytes,omitempty"`
	Pull    int64        `json:"pullBytes,omitempty"`

	user        string
	Account     string `json:"account,omitempty"`
	Tier        string `json:"tier,omitempty"`
	Payment     string `json:"payment,omitempty"`
	Phone       string `json:"phone,omitempty"`
	Computer    string `json:"computer,omitempty"`
	Capability  string `json:"capability,omitempty"`
	LastSeen    int64  `json:"lastSeen,omitempty"`
	RecoveredAt int64  `json:"recoveredAt,omitempty"`
	AttemptAt   int64  `json:"attemptAt,omitempty"`

	Number     int64  `json:"number"`
	Seconds    int64  `json:"seconds"`
	Bytes      int64  `json:"bytes"`
	Attempts   int    `json:"attempts"`
	Stage      string `json:"stage"`
	Previous   string `json:"previous,omitempty"`
	PreviousAt int64  `json:"previousAt,omitempty"`
}
type probeSummary struct {
	latest   time.Time
	resultAt time.Time
	result   string
	count    int
	stage    string
}

// Keep user and device keys in memory only. Match recent attempts by bound
// computer, not by account alone. Do not infer an ICE failure from silence.
func (m *routeMeter) dashboard(details bool) map[string]any {
	probes := make(map[string]probeSummary)
	now := time.Now()
	m.Lock()
	for key, last := range m.lastProbe {
		if now.Sub(last.latest) > time.Hour {
			delete(m.lastProbe, key)
			continue
		}
		probes[key] = last
	}
	for _, s := range m.sessions {
		if !s.until.After(now) {
			continue
		}
		p := probes[s.viewer]
		p.count++
		if at := s.until.Add(-time.Minute); at.After(p.latest) {
			p.latest = at
			p.stage = s.failure
			if s.privateNode {
				p.stage = "private"
			} else if s.confirmed {
				p.stage = "direct"
			} else if p.stage == "" {
				p.stage = "unknown"
			}
		}
		probes[s.viewer] = p
	}
	m.Unlock()
	return m.live.withProbes(probes, details)
}
func (m *liveRoutes) snapshot() map[string]any { return m.withProbes(nil, false) }
func (m *liveRoutes) withProbes(probes map[string]probeSummary, details bool) map[string]any {
	m.Lock()
	defer m.Unlock()
	now := time.Now()
	by := map[string]map[string]bool{"direct": {}, "relay": {}, "private": {}}
	rows := []relayRow{}
	direct := []relayRow{}
	for k, c := range m.clients {
		if now.Sub(c.seen) > time.Minute {
			delete(m.clients, k)
		}
	}
	for k, v := range m.viewers {
		if now.Sub(v.at) > 16*time.Second {
			delete(m.viewers, k)
			continue
		}
		by[v.route][v.user] = true
		if v.route == "relay" || (details && v.route == "direct") {
			p := probes[k]
			c := m.clients[k]
			row := relayRow{Still: v.still, Pull: v.pull, Encoder: c.encoder, user: v.user, Number: v.number, Seconds: int64(now.Sub(v.since).Seconds()), Bytes: v.bytes, Attempts: p.count, Stage: p.stage, Phone: c.phone, Computer: c.computer, Capability: c.capability}
			if p.stage == "unknown" && p.result != "" && now.Sub(p.resultAt) < time.Minute && p.resultAt.Before(p.latest) && !p.resultAt.Before(v.since.Add(-15*time.Second)) {
				row.Previous = p.result
				row.PreviousAt = p.resultAt.Unix()
			}
			if !p.latest.IsZero() {
				row.AttemptAt = p.latest.Unix()
			}
			if v.route == "direct" {
				row.LastSeen = v.at.Unix()
				direct = append(direct, row)
			} else {
				rows = append(rows, row)
			}
		}
	}
	result := map[string]any{"private": len(by["private"]), "direct": len(by["direct"]), "relay": len(by["relay"])}
	if details {
		result["failures"], result["failure"] = issueRows(&m.failed, now)
		result["errors"], result["error"] = issueRows(&m.blocked, now)
	}
	total := func(row relayRow) int64 { return row.Bytes + row.Still + row.Pull }
	sort.Slice(rows, func(i, j int) bool {
		if total(rows[i]) == total(rows[j]) {
			return rows[i].Number < rows[j].Number
		}
		return total(rows[i]) > total(rows[j])
	})
	// The owner can search every active computer, including low-traffic relays.
	if !details && len(rows) > 50 {
		rows = rows[:50]
	}
	result["relays"] = rows
	if details {
		sort.Slice(direct, func(i, j int) bool { return direct[i].Number > direct[j].Number })
		result["directs"] = direct
	}
	if data, err := os.ReadFile("/sys/class/net/eth0/statistics/tx_bytes"); err == nil {
		if n, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64); err == nil {
			elapsed := now.Sub(m.at).Seconds()
			if elapsed >= 1 {
				if !m.at.IsZero() && elapsed <= 15 && n >= m.prior {
					m.rate = float64(n-m.prior) * 8 / elapsed / 1e6
				} else {
					m.rate = -1
				}
				m.at = now
				m.prior = n
			}
			if m.rate >= 0 {
				result["egress"] = m.rate
			}
		}
	}
	return result
}
