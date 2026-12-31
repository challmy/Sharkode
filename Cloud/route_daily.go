package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	bolt "go.etcd.io/bbolt"
	"time"
)

// Only keep daily unlinkable keys while late first-frame reports can arrive.
// Long term records consist solely of aggregate counters.
type dailyProbe struct {
	Day, Key, First, Success string
	Opening                  string `json:",omitempty"`
	Any, Seen                bool
	RelayNew                 bool `json:",omitempty"`
}

var probeFields = []string{"watchDirectUs", "watchRelayUs", "watchSwitches", "relayStarts", "relayDownBytes", "relayDeliveryUs",
	"relayShownStarts", "relayShownBytes", "relayShownUs", "relayNewBytes", "relayNew30",
	"remoteActive", "viewers", "firstDirect", "everDirect", "under1s", "under3s", "under8s", "slow", "gather", "signal", "media", "ice", "ice_answer", "ice_channel", "ice_family", "ice_dual6", "ice_noMap", "ice_phoneMap", "ice_hostMap", "ice_bothMap"}

func (g *gateway) probeKey(day, user string) string {
	h := hmac.New(sha256.New, g.signing)
	h.Write([]byte("daily-probe/v1/" + day + "/" + user))
	return "/probe/" + day + "/" + hex.EncodeToString(h.Sum(nil)[:16])
}

// Caller holds the same lock as session deduplication. A late reply for
// attempt one still counts as a first success if attempt two finished first.
func (g *gateway) markProbe(day, user, key string, direct bool) {
	m := &g.routes
	p := dailyProbe{Day: day, Key: g.probeKey(day, user), Any: direct}
	if direct {
		p.Success = fingerprint(key)
	} else {
		p.First = fingerprint(key)
	}
	m.daily = append(m.daily, p)
}

func storeProbe(t *bolt.Tx, p dailyProbe) error {
	var prev dailyProbe
	if err := load(t, "counts", p.Key, &prev); err != nil {
		return err
	}
	prefix := "/transport/" + p.Day + "/"
	if p.RelayNew {
		if prev.RelayNew {
			return nil
		}
		prev.RelayNew = true
		if err := bump(t, prefix+"relayNew30", 1); err != nil {
			return err
		}
		return save(t, "counts", p.Key, prev)
	}
	if p.Opening != "" {
		if prev.First == "" && p.First != "" {
			prev.First = p.First
			if err := bump(t, prefix+"exp/"+p.Opening+"/users", 1); err != nil {
				return err
			}
		}
		if p.Success != "" && p.Success == prev.First && prev.Success == "" {
			prev.Success = p.Success
			if err := bump(t, prefix+"exp/"+p.Opening+"/firstUsers", 1); err != nil {
				return err
			}
		}
		return save(t, "counts", p.Key, prev)
	}
	if (p.Seen || p.Any) && !prev.Seen {
		prev.Seen = true
		if err := bump(t, prefix+"remoteActive", 1); err != nil {
			return err
		}
	}
	if p.Seen {
		return save(t, "counts", p.Key, prev)
	}
	if prev.First == "" {
		if p.First == "" {
			return nil
		}
		prev.First = p.First
		if err := bump(t, prefix+"viewers", 1); err != nil {
			return err
		}
	}
	if p.Any && !prev.Any {
		prev.Any = true
		if err := bump(t, prefix+"everDirect", 1); err != nil {
			return err
		}
	}
	if prev.Success == "" && prev.First == p.Success {
		prev.Success = p.Success
		if err := bump(t, prefix+"firstDirect", 1); err != nil {
			return err
		}
	}
	return save(t, "counts", p.Key, prev)
}
func pruneProbes(t *bolt.Tx, now time.Time) error {
	bWatch := bucket(t, "counts")
	cutoff := "/watch/" + bizDate(now).AddDate(0, 0, -6).Format(time.DateOnly)
	for {
		k, _ := bWatch.Cursor().Seek([]byte("/watch/"))
		if k == nil || string(k) >= cutoff {
			break
		}
		if e := bWatch.Delete(k); e != nil {
			return e
		}
	}
	limit := "/probe/" + now.UTC().Add(8*time.Hour-24*time.Hour).Format(time.DateOnly)
	b := bucket(t, "counts")
	for {
		k, _ := b.Cursor().Seek([]byte("/probe/"))
		if k == nil || string(k) >= limit {
			return nil
		}
		if err := b.Delete(k); err != nil {
			return err
		}
	}
}

// Called once per relay stream per day, never per frame.
func (g *gateway) relayDay(day, user string) {
	if g.biz == nil {
		return
	}
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	m.daily = append(m.daily, dailyProbe{Key: g.probeKey(day, user), Day: day, Seen: true})
	g.countLocked(day+"/relayStarts", 1)
}

// Measured encrypted bytes leaving the preview WebSocket for the viewer.
// Count only intervals bracketed by two successful writes on the same
// stream. Do not turn signalling time or an idle socket into playback.
type relayUsage struct {
	day       string
	last      time.Time
	confirmed bool
	streak    time.Duration
	qualified bool
}

func (g *gateway) recordDelivery(s *relayUsage, user, day string, n int64, now time.Time, receipt *previewReceipt) {
	if n <= 0 || g.biz == nil {
		return
	}
	if s.day != day {
		g.relayDay(day, user)
		*s = relayUsage{day: day}
	}
	elapsed := now.Sub(s.last)
	s.last = now
	m := &g.routes
	m.Lock()
	defer m.Unlock()
	g.countLocked(day+"/relayDownBytes", int(n))
	if elapsed > 0 && elapsed <= 16*time.Second {
		g.countLocked(day+"/relayDeliveryUs", int(elapsed.Microseconds()))
	}
	if receipt == nil {
		return
	}
	// Only measure subsequent successful writes and intervals bounded
	// by them. No credit for time before the first confirmed write.
	g.countLocked(day+"/relayShownBytes", int(n))
	if !s.confirmed {
		s.confirmed = true
		g.countLocked(day+"/relayShownStarts", 1)
	} else if elapsed > 0 && elapsed <= 16*time.Second {
		s.streak += elapsed
		g.countLocked(day+"/relayShownUs", int(elapsed.Microseconds()))
	} else {
		s.streak = 0
	}
	if receipt.newDay == day {
		g.countLocked(day+"/relayNewBytes", int(n))
		if !s.qualified && s.streak >= 30*time.Second {
			s.qualified = true
			m.daily = append(m.daily, dailyProbe{Day: day, Key: g.probeKey(day, "relay-new/"+user), RelayNew: true})
		}
	}
}
