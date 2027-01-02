package peer

import (
	"sync/atomic"
	"time"

	"github.com/pion/ice/v4"
)

// One planner per connection. Only the controlling ICE loop writes path state.
// Counters come from the RTP reader, before decoder or UI backpressure.
type pathPlanner struct {
	timing              repairClock
	enabled             atomic.Bool
	wake                atomic.Pointer[func()]
	change              atomic.Pointer[time.Time]
	backup              atomic.Bool
	pause               atomic.Pointer[motionCheck]
	frames, gaps, bytes atomic.Uint64

	selected                                      uint64
	paths                                         map[uint64]*pathSample
	lastTick, lastSwitch, lastProposal, lastFrame time.Time
	prevFrames, prevGaps, prevBytes               uint64
	badMedia                                      int
}

type pathSample struct {
	seen                      uint64
	rtt, jitter               time.Duration
	recent                    [3]time.Duration
	lastProbe                 time.Time
	samples, misses, attempts int
	awaiting                  bool
	avoidUntil                time.Time
}

func newPathPlanner() *pathPlanner { return &pathPlanner{paths: make(map[uint64]*pathSample)} }

func (m *pathSample) observe(p ice.CandidatePath, active bool, now time.Time) {
	if p.Valid && p.Responses > m.seen && p.RTT > 0 && p.Age < 2*time.Second && (!active || p.Age < 1200*time.Millisecond) {
		if m.misses > 1 {
			m.samples = 0
		}
		m.recent[m.samples%3] = p.RTT
		sample := p.RTT
		if m.samples >= 2 {
			// One delayed keepalive should not cause migration.
			a, b, c := m.recent[0], m.recent[1], m.recent[2]
			sample = max(min(a, b), min(max(a, b), c))
		}
		if m.samples == 0 || m.samples == 2 {
			m.rtt = sample
			m.jitter = 0
		} else {
			delta := sample - m.rtt
			m.rtt += delta / 3
			if delta < 0 {
				delta = -delta
			}
			m.jitter += (delta - m.jitter) / 3
		}
		m.seen = p.Responses
		m.samples++
		m.attempts = 0 // A fresh round trip restores the unverified-path budget.
		m.misses = 0
		m.awaiting = false
	} else if (active && p.Age >= 1200*time.Millisecond) || (m.awaiting && now.Sub(m.lastProbe) >= 900*time.Millisecond) {
		m.misses++
		m.awaiting = false
	}
}
func (m *pathSample) cost() time.Duration { return m.rtt + m.jitter/2 }

// A quiet screen or a single lost packet isn't congestion. Repeated gaps in
// a moving stream, or a long interruption, justify trying a comparable path.
func (p *pathPlanner) media(now time.Time) (degraded, stalled bool) {
	f, g, b := p.frames.Load(), p.gaps.Load(), p.bytes.Load()
	frames, gaps, bytes := f-p.prevFrames, g-p.prevGaps, b-p.prevBytes
	p.prevFrames, p.prevGaps, p.prevBytes = f, g, b
	if frames > 0 {
		p.lastFrame = now
	}
	if gaps >= 2 && (gaps*10 >= frames || bytes < 32<<10) {
		p.badMedia++
	} else {
		p.badMedia = 0
	}
	return p.badMedia >= 2, gaps > 0 && !p.lastFrame.IsZero() && now.Sub(p.lastFrame) >= 2*time.Second
}

// The OS notification can only wake the controlling ICE loop. It carries
// neither a candidate nor a request to migrate. Ignore duplicate callbacks.
func (p *pathPlanner) BindPathWake(f func()) { p.wake.Store(&f) }
func (p *pathPlanner) RecheckSince() time.Time {
	var at time.Time
	if changed := p.change.Load(); changed != nil {
		at = *changed
	}
	// Actual OS notifications supersede speculative pauses. A subsequent
	// complete frame withdraws the media hint even before consent returns.
	if paused := p.pause.Load(); paused != nil && paused.at.After(at) && p.frames.Load() == paused.frames {
		at = paused.at
	}
	return at
}
func (p *Link) NetworkChanged() {
	select {
	case <-p.done:
		return
	default:
	}
	m := p.planner
	if m == nil || !m.enabled.Load() {
		return
	}
	wake := m.wake.Load()
	if wake == nil {
		return
	}
	old := m.change.Load()
	now := time.Now()
	if old != nil && now.Sub(*old) < 2*time.Second {
		return
	}
	if m.change.CompareAndSwap(old, &now) {
		last := p.wire.lastPacket.Load()
		(*wake)()
		// A stationary desktop may naturally stay silent past the handoff
		// deadline. Probe once on the settled path before replacing ICE.
		if last > 0 && p.pc != nil && p.wire.ssrc.Load() != 0 && !p.UsingPrivateRelay() {
			time.AfterFunc(450*time.Millisecond, func() {
				select {
				case <-p.done:
					return
				default:
				}
				if m.change.Load() == &now && p.wire.lastPacket.Load() == last && !p.CaptureFailed() && !p.UsingPrivateRelay() {
					p.RequestRefresh()
				}
			})
		}
	}
}

func (p *pathPlanner) LiveChecksEnabled() bool { return p.enabled.Load() }

func (p *pathPlanner) PlanICE(current uint64, paths []ice.CandidatePath) (uint64, []uint64) {
	if !p.enabled.Load() {
		return 0, nil
	}
	return p.plan(time.Now(), current, paths)
}

func (p *pathPlanner) plan(now time.Time, current uint64, paths []ice.CandidatePath) (uint64, []uint64) {
	changed := p.RecheckSince()
	force := changed.After(p.lastTick)
	actual := p.change.Load()
	newNetwork := actual != nil && actual.After(p.lastTick)
	hinted := false
	cadence := 800 * time.Millisecond
	for _, v := range paths {
		if v.ID == current {
			elapsed := now.Sub(changed)
			hinted = elapsed >= 0 && elapsed < 2*time.Second && v.Age > elapsed
			if hinted {
				cadence = 120 * time.Millisecond
			} else if v.Age >= 1200*time.Millisecond {
				cadence = 240 * time.Millisecond
			}
			break
		}
	}
	if !force && now.Sub(p.lastTick) < cadence {
		return 0, nil
	}
	p.lastTick = now
	degraded, stalled := p.media(now)
	if current != p.selected {
		if p.selected != 0 {
			p.lastSwitch = now
		}
		p.selected = current
		p.badMedia = 0
		if p.prevFrames > 0 {
			p.lastFrame = now
		}
		degraded, stalled = false, false
	}
	var active *pathSample
	var activePreferred, backup bool
	for _, v := range paths {
		m := p.paths[v.ID]
		if m == nil {
			m = &pathSample{}
			p.paths[v.ID] = m
		}
		// A route that failed on Wi-Fi may work on cellular. Give each
		// exhausted alternative one new check, never for a media-only hint.
		if newNetwork && v.ID != current && !v.Valid && m.attempts >= 3 {
			m.attempts = 2
			m.lastProbe = time.Time{}
			m.awaiting = false
		}
		if force && v.ID != current && v.Valid {
			// Require a new round trip on a known backup after this network change.
			m.lastProbe = time.Time{}
			m.awaiting = false
		}
		if v.ID == current && hinted {
			if force {
				m.misses = 0
			} else {
				m.misses++
			}
		} else {
			m.observe(v, v.ID == current, now)
		}
		if v.ID == current {
			active = m
			activePreferred = v.Preferred
		} else if v.Valid && v.Age < 12*time.Second && m.misses < 2 {
			backup = true
		}
	}
	p.backup.Store(backup && active != nil)
	if active == nil || len(paths) < 2 {
		return 0, nil
	}
	urgent := active.misses >= 2 || stalled
	probes := p.probes(now, current, paths, hinted || active.misses > 0 || stalled || degraded, active.cost() < 10*time.Millisecond)
	maxAge := 1800 * time.Millisecond
	if urgent {
		maxAge = 1100 * time.Millisecond
	}
	var best uint64
	var bestCost time.Duration
	var bestPreferred bool
	for _, v := range paths {
		if v.ID == current {
			continue
		}
		m := p.paths[v.ID]
		if hinted && (!urgent || v.Age >= now.Sub(changed)) {
			continue
		}
		if !v.Valid || m.misses != 0 || v.Age >= maxAge || m.samples < 2 || (!urgent && now.Before(m.avoidUntil)) {
			continue
		}
		score := m.cost()
		if !urgent {
			if m.samples < 3 || active.samples < 3 || now.Sub(p.lastSwitch) < 12*time.Second {
				continue
			}
			margin := max(10*time.Millisecond, active.cost()/5)
			if !degraded && v.Preferred != activePreferred {
				// A healthy manual choice outranks a faster different network.
				if activePreferred {
					continue
				}
			} else if score+margin >= active.cost() && !(degraded && score <= active.cost()+8*time.Millisecond) {
				continue
			}
		}
		preferred := v.Preferred && !urgent && !degraded
		if best == 0 || (preferred && !bestPreferred) || (preferred == bestPreferred && score < bestCost) {
			bestPreferred = preferred
			best = v.ID
			bestCost = score
		}
	}
	if best != 0 && (now.Sub(p.lastProposal) >= 2*time.Second || urgent && now.Sub(p.lastProposal) >= time.Second) {
		p.lastProposal = now
		if degraded || stalled {
			active.avoidUntil = now.Add(30 * time.Second)
		}
		return best, probes
	}
	return 0, probes
}

// Limit extra checks even on hosts with many network interfaces. Prefer known
// working backups during recovery. Oldest probe first prevents starvation.
func (p *pathPlanner) probes(now time.Time, current uint64, paths []ice.CandidatePath, recovering, fast bool) []uint64 {
	const budget = 3
	probes := make([]uint64, 0, budget)
	for len(probes) < budget {
		var next uint64
		var priority, valid bool
		for _, v := range paths {
			if v.ID == current {
				continue
			}
			m := p.paths[v.ID]
			if !v.Valid && m.attempts >= 3 {
				continue
			}
			interval := 900 * time.Millisecond
			if !recovering {
				if fast && m.samples >= 3 {
					interval = 9 * time.Second
				}
				if m.misses >= 2 {
					interval = 12 * time.Second
				}
			}
			if now.Sub(m.lastProbe) < interval {
				continue
			}
			proven := recovering && v.Valid && m.misses < 2
			if next == 0 || (proven && !priority) || (proven == priority && m.lastProbe.Before(p.paths[next].lastProbe)) {
				next, priority, valid = v.ID, proven, v.Valid
			}
		}
		if next == 0 {
			break
		}
		m := p.paths[next]
		m.lastProbe = now
		m.awaiting = true
		if !valid {
			m.attempts++
		}
		probes = append(probes, next)
	}
	return probes
}
