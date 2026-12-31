// SPDX-License-Identifier: MIT
package ice

import (
	"context"
	"time"
)

// CandidatePath exposes a read-only snapshot for one ICE event-loop tick.
// A policy cannot add addresses, bypass connectivity checks, or select an
// unvalidated pair. The implementation must never block or reenter the agent.
type CandidatePath struct {
	ID        uint64
	Valid     bool
	Preferred bool
	RTT, Age  time.Duration
	Responses uint64
}

type PathPolicy interface {
	LiveChecksEnabled() bool
	BindPathWake(func())
	RecheckSince() time.Time
	PreferredICE(local, remote string) bool
	PlanICE(current uint64, paths []CandidatePath) (nominate uint64, probes []uint64)
}

func preferredICEPair(policy PathPolicy, pair *CandidatePair) bool {
	if endpoint, ok := policy.(interface {
		PreferredICEEndpoint(string, string, int) bool
	}); ok && pair.Remote.NetworkType().IsUDP() {
		return endpoint.PreferredICEEndpoint(pair.Local.Address(), pair.Remote.Address(), pair.Remote.Port())
	}
	return policy.PreferredICE(pair.Local.Address(), pair.Remote.Address())
}

func (s *controllingSelector) applyPolicy(policy PathPolicy) {
	a := s.agent
	current := a.getSelectedPair()
	if current == nil || len(a.checklist) < 2 || !policy.LiveChecksEnabled() {
		return
	}
	paths := make([]CandidatePath, 0, len(a.checklist))
	for _, p := range a.checklist {
		if p.state == CandidatePairStateFailed || (p != current && a.deferUDPProbe(p)) {
			continue
		}
		paths = append(paths, CandidatePath{ID: p.ID(), Preferred: policy.PreferredICE(p.Local.Address(), p.Remote.Address()), Valid: p.state == CandidatePairStateSucceeded,
			RTT: time.Duration(p.CurrentRoundTripTime() * float64(time.Second)), Age: time.Since(p.LastResponseReceivedAt()), Responses: p.ResponsesReceived()})
	}
	next, probes := policy.PlanICE(current.ID(), paths)
	if next == 0 && current.ResponsesReceived() > 0 {
		for _, alt := range paths {
			if alt.ID != current.ID() && alt.Valid && alt.Age < 12*time.Second {
				s.watchConsent(current, policy.RecheckSince())
				break
			}
		}
	}
	for _, id := range probes {
		p := a.pairsByID[id]
		if p == nil || p == current || p.state == CandidatePairStateFailed {
			continue
		}
		if p.state == CandidatePairStateWaiting {
			p.state = CandidatePairStateInProgress
		}
		s.PingCandidate(p.Local, p.Remote)
	}
	if next == 0 {
		return
	}
	if p := a.pairsByID[next]; p != nil && p != current && p.state == CandidatePairStateSucceeded {
		if err := a.RenominateCandidate(p.Local, p.Remote); err != nil {
			a.log.Warnf("ICE renomination: %v", err)
		}
	}
}

// Prefer an already validated pair for initial nomination, even when the
// answering peer does not support renomination. Bound the wait for checks on
// a configured but unreachable network. Normal ICE never pays this delay.
func (s *controllingSelector) initialChoice(fallback *CandidatePair) *CandidatePair {
	policy, ok := s.agent.net.(PathPolicy)
	if !ok || fallback == nil {
		return fallback
	}
	// Manual addresses compete with discovered paths. Break near ties only.
	if direct, ok := policy.(interface{ HasPreferredICEEndpoint() bool }); ok && direct.HasPreferredICEEndpoint() {
		fastest := fallback
		var manual *CandidatePair
		for _, pair := range s.agent.checklist {
			if pair.state != CandidatePairStateSucceeded || pair.CurrentRoundTripTime() <= 0 ||
				!s.isNominatable(pair.Local) || !s.isNominatable(pair.Remote) {
				continue
			}
			if fastest.CurrentRoundTripTime() <= 0 || pair.CurrentRoundTripTime() < fastest.CurrentRoundTripTime() {
				fastest = pair
			}
			if preferredICEPair(policy, pair) && (manual == nil || pair.CurrentRoundTripTime() < manual.CurrentRoundTripTime()) {
				manual = pair
			}
		}
		if manual != nil {
			if manual.CurrentRoundTripTime() <= fastest.CurrentRoundTripTime()+0.010 {
				return manual
			}
		} else if due := s.startTime.Add(80 * time.Millisecond); time.Now().Before(due) {
			s.scheduleChoice(due)
			return nil
		}
		return fastest
	}
	if preferredICEPair(policy, fallback) {
		return fallback
	}
	var best *CandidatePair
	pending := false
	for _, pair := range s.agent.checklist {
		if pair.state == CandidatePairStateFailed || !preferredICEPair(policy, pair) {
			continue
		}
		if pair.state != CandidatePairStateSucceeded || !s.isNominatable(pair.Local) || !s.isNominatable(pair.Remote) {
			pending = true
			continue
		}
		if best == nil || pair.priority() > best.priority() {
			best = pair
		}
	}
	if best != nil {
		return best
	}
	if pending && time.Since(s.startTime) < 200*time.Millisecond {
		return nil
	}
	return fallback
}

// Do not wait for the next 200 ms polling tick when a validated response
// already satisfies the normal nomination policy. If a candidate type has
// a minimum wait, schedule one re-evaluation, never a second round of pings.
func (s *controllingSelector) tryNomination(schedule bool) bool {
	a := s.agent
	p := s.initialChoice(a.getBestValidCandidatePair())
	if p == nil {
		return false
	}
	wait := max(s.acceptanceWait(p.Local), s.acceptanceWait(p.Remote))
	// Only compare proven paths. Never hold back a working LAN path to wait for IPv6.
	if ranker, ok := a.net.(interface{ InitialRank(string, string) int }); ok && p.state == CandidatePairStateSucceeded {
		rank := ranker.InitialRank(p.Local.Address(), p.Remote.Address())
		if wait > 0 {
			for _, other := range a.checklist {
				if other.state != CandidatePairStateSucceeded || other.CurrentRoundTripTime() <= 0 || other.CurrentRoundTripTime() > p.CurrentRoundTripTime() {
					continue
				}
				if policy, ok := a.net.(PathPolicy); ok && preferredICEPair(policy, p) && !preferredICEPair(policy, other) {
					continue
				}
				score := ranker.InitialRank(other.Local.Address(), other.Remote.Address())
				better := score > rank
				if policy, ok := a.net.(interface {
					PreferInitial(float64, float64, int, int) bool
				}); ok {
					better = policy.PreferInitial(p.CurrentRoundTripTime(), other.CurrentRoundTripTime(), rank, score)
				}
				if better && s.isNominatable(other.Local) && s.isNominatable(other.Remote) {
					p, rank = other, score
					wait = max(s.acceptanceWait(p.Local), s.acceptanceWait(p.Remote))
				}
			}
		}
		if rank == 2 && wait > 45*time.Millisecond {
			wait = 45 * time.Millisecond
		}
	}
	due := s.startTime.Add(wait)
	if time.Now().Before(due) {
		if schedule {
			s.scheduleChoice(due)
		}
		return false
	}
	s.clearChoice()
	p.nominated = true
	s.nominatedPair = p
	s.nominatePair(p)
	return true
}

func (s *controllingSelector) scheduleChoice(due time.Time) {
	if s.nextChoice != nil && !due.Before(s.choiceDue) {
		return
	}
	s.clearChoice()
	s.choiceDue = due
	a := s.agent
	s.nextChoice = time.AfterFunc(time.Until(due), func() {
		_ = a.loop.Run(a.loop, func(context.Context) {
			if a.getSelector() != s || s.choiceDue != due || s.nominatedPair != nil || a.getSelectedPair() != nil {
				return
			}
			s.clearChoice()
			s.tryNomination(true)
		})
	})
}

func (s *controllingSelector) clearChoice() {
	if s.nextChoice != nil {
		s.nextChoice.Stop()
		s.nextChoice = nil
	}
	s.choiceDue = time.Time{}
}

func (s *controllingSelector) clearRecovery() {
	if s.recovery != nil {
		s.recovery.Stop()
		s.recovery = nil
	}
}

// Arm only for a previously validated backup. A successful consent response
// cancels the timer, so a static desktop never adds a packet. Two misses are
// still required by the planner. Bound the burst on high RTT or total outage.
func (s *controllingSelector) watchConsent(pair *CandidatePair, change time.Time) {
	a := s.agent
	last := pair.LastResponseReceivedAt()
	hinted := change.After(last) && time.Since(change) < 2*time.Second
	if last.IsZero() || (!hinted && time.Since(last) >= 3200*time.Millisecond) {
		return
	}
	// A fresh network hint must supersede an older pending watchdog. Otherwise
	// loss immediately after a successful response may cost a full heartbeat.
	newHint := hinted && change.After(s.lastRecoveryTick)
	if newHint {
		s.clearRecovery()
	} else if s.recovery != nil {
		return
	}
	minimum := 270 * time.Millisecond
	if hinted {
		minimum = 135 * time.Millisecond
	}
	probeAfter := max(minimum, min(800*time.Millisecond, 3*time.Duration(pair.CurrentRoundTripTime()*float64(time.Second))))
	// A long RTT can put the previous reply less than a second ago.
	// Don't consume the only wakeup before the planner can count a miss.
	if !hinted {
		probeAfter = max(probeAfter, 1220*time.Millisecond-time.Since(last))
	}
	if !newHint && time.Since(s.lastRecoveryTick) < minimum-15*time.Millisecond {
		return
	}
	s.lastRecoveryTick = time.Now()
	tick := s.lastRecoveryTick
	s.recovery = time.AfterFunc(probeAfter, func() {
		_ = a.loop.Run(a.loop, func(context.Context) {
			if a.getSelector() != s || tick != s.lastRecoveryTick {
				return
			}
			s.recovery = nil
			if a.getSelectedPair() == pair && pair.LastResponseReceivedAt() == last && (hinted || time.Since(last) >= 1200*time.Millisecond) {
				a.requestConnectivityCheck()
			}
		})
	})
}

// With address/port filtering our first outbound check can arrive before
// the remote NAT has a matching entry. An authenticated inbound request is
// a reason to retry that exact pair, never proof that it works both ways.
// Let a normal response win first and bound triggered checks per generation.
func (s *controllingSelector) recheckInbound(pair *CandidatePair) {
	a := s.agent
	if _, ok := a.net.(PathPolicy); !ok || a.lite || s.triggered >= 2 ||
		pair.RequestsReceived() != 1 || s.nominatedPair != nil || a.getSelectedPair() != nil ||
		(pair.state != CandidatePairStateWaiting && pair.state != CandidatePairStateInProgress) {
		return
	}
	s.triggered++
	generation := s.startTime
	sent := pair.RequestsSent()
	time.AfterFunc(28*time.Millisecond, func() {
		_ = a.loop.Run(a.loop, func(context.Context) {
			if a.getSelector() != s || s.startTime != generation || s.nominatedPair != nil || a.getSelectedPair() != nil ||
				a.deferUDPProbe(pair) ||
				a.pairsByID[pair.ID()] != pair || pair.RequestsSent() != sent || pair.bindingRequestCount >= a.maxBindingRequests ||
				(pair.state != CandidatePairStateWaiting && pair.state != CandidatePairStateInProgress) {
				return
			}
			pair.state = CandidatePairStateInProgress
			pair.bindingRequestCount++
			s.PingCandidate(pair.Local, pair.Remote)
		})
	})
}
