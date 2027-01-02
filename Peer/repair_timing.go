package peer

import (
	"sync/atomic"
	"time"
)

// The ICE event loop publishes only the selected pair. Media never calls
// back into ICE or polls WebRTC statistics while handling an incoming packet.
type repairTiming struct {
	at  time.Time
	rtt time.Duration
}

func (r *routeNet) SelectedPathTiming(rtt time.Duration) {
	if r == nil || r.pathPlanner == nil {
		return
	}
	r.timing.record(time.Now(), rtt)
}

type repairClock struct{ sample atomic.Pointer[repairTiming] }

func (c *repairClock) record(at time.Time, rtt time.Duration) {
	if rtt <= 0 {
		c.sample.Store(nil)
		return
	}
	c.sample.Store(&repairTiming{at, rtt})
}

func (p *Link) repairBudget(now time.Time) time.Duration {
	if p.planner == nil {
		return gapRepairBudget
	}
	t := p.planner.timing.sample.Load()
	if t == nil || now.Before(t.at) || now.Sub(t.at) > 5*time.Second {
		return gapRepairBudget
	}
	if changed := p.planner.change.Load(); changed != nil && !t.at.After(*changed) {
		return gapRepairBudget
	}
	// Include a scheduling margin, but bound latency and memory even on a
	// stalled cellular link. Complete IDRs still jump the gap immediately.
	rtt := min(t.rtt, 120*time.Millisecond)
	return max(gapRepairBudget, min(120*time.Millisecond, rtt+rtt/4+10*time.Millisecond))
}
