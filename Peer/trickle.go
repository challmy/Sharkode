package peer

import (
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v4"
	w "github.com/pion/webrtc/v4"
)

const trickleAttribute = "a=x-sharkode-trickle:1\r\n"
const maxUpdates = 48

var errUpdate = errors.New("invalid or expired ICE update")

type candidateUpdate struct {
	Generation     string
	Lines          []string
	Complete       bool
	DirectLoopback bool `json:",omitempty"`
}
type exchangeState struct {
	sync.Mutex
	requested, enabled bool
	expires            time.Time
	seen               map[string]bool
	remoteDone         bool
	applied            int
	lastRemote         time.Time
	advertised         []string
	seeded             bool
}

// EnableTrickle is only used when the paired host explicitly advertises support.
func (p *Link) EnableTrickle() { p.updates.requested = true }
func iceGeneration(d *w.SessionDescription) string {
	if d != nil {
		for _, line := range strings.Split(d.SDP, "\r\n") {
			if u, ok := strings.CutPrefix(line, "a=ice-ufrag:"); ok {
				return u
			}
		}
	}
	return ""
}

func (p *Link) startUpdates() {
	s := &p.updates
	s.Lock()
	defer s.Unlock()
	s.enabled = true
	s.expires = time.Now().Add(18 * time.Second)
	s.seen = make(map[string]bool)
}
func (p *Link) updatesOpen() bool {
	select {
	case <-p.done:
		return false
	default:
	}
	return p.updates.enabled && time.Now().Before(p.updates.expires)
}

// Send bounded snapshots rather than deltas: losing one cloud response cannot
// lose an address or reorder the end marker. Never leave the paired RPC lane.
func (p *Link) CandidateBatch() string {
	s := &p.updates
	s.Lock()
	defer s.Unlock()
	if !p.updatesOpen() {
		return ""
	}
	complete := p.pc.ICEGatheringState() == w.ICEGatheringStateComplete
	d := p.pc.LocalDescription()
	u := candidateUpdate{Generation: iceGeneration(d), Complete: complete}
	u.DirectLoopback = p.network.directLoopbackReady.Load()
	if u.Generation == "" {
		return ""
	}
	s.advertised = snapshotLines(d.SDP, s.advertised, complete)
	u.Lines = s.advertised
	data, _ := json.Marshal(u)
	if len(data) > 20480 {
		return ""
	}
	return string(data)
}

// Snapshots are monotonic. Reserve room for two late candidates of each
// address family/type until gathering completes, then fill unused slots.
// This also bounds the number of distinct lines over the entire exchange.
func snapshotLines(sdp string, previous []string, complete bool) []string {
	out := previous
	seen := make(map[string]bool, len(out))
	var counts [4]int
	group := func(c string) int {
		f := strings.Fields(c)
		if len(f) < 8 || f[1] != "1" || !(strings.EqualFold(f[2], "udp") || (strings.EqualFold(f[2], "tcp") && strings.Contains(c, "tcptype passive"))) {
			return -1
		}
		g := 0
		if strings.Contains(f[4], ":") {
			g++
		}
		if f[7] == "srflx" {
			g += 2
		}
		return g
	}
	for _, c := range previous {
		seen[c] = true
		counts[group(c)]++
	}
	lines := strings.Split(sdp, "\r\n")
	for pass := 0; pass <= 1; pass++ {
		for _, line := range lines {
			if len(out) >= maxUpdates {
				return out
			}
			c, ok := strings.CutPrefix(line, "a=candidate:")
			if !ok || len(c) > 384 || seen[c] {
				continue
			}
			g := group(c)
			if g < 0 {
				continue
			}
			if pass == 0 {
				reserved := 0
				for i, n := range counts {
					if i != g {
						reserved += max(0, 2-n)
					}
				}
				if len(out) >= maxUpdates-reserved {
					continue
				}
			}
			seen[c] = true
			counts[g]++
			out = append(out, c)
		}
		if !complete {
			break
		}
	}
	return out
}

func (p *Link) ApplyBatch(raw string) error {
	s := &p.updates
	s.Lock()
	defer s.Unlock()
	var u candidateUpdate
	if !p.updatesOpen() || len(raw) > 20480 || json.Unmarshal([]byte(raw), &u) != nil || len(u.Lines) > maxUpdates || u.Generation == "" || u.Generation != iceGeneration(p.pc.RemoteDescription()) {
		return errUpdate
	}
	if s.remoteDone {
		return nil
	}
	if !s.seeded {
		// SetRemoteDescription already gave these exact candidates to ICE.
		// Replay must not postpone the "no new addresses" deadline.
		for _, line := range strings.Split(p.pc.RemoteDescription().SDP, "\r\n") {
			if c, ok := strings.CutPrefix(line, "a=candidate:"); ok {
				s.seen[c] = true
			}
		}
		s.seeded = true
	}
	pending := make([]string, 0, len(u.Lines))
	batch := map[string]bool{}
	for _, line := range u.Lines {
		if s.seen[line] || batch[line] {
			continue
		}
		if len(line) > 384 || strings.ContainsAny(line, "\r\n\x00") || s.applied+len(pending) >= maxUpdates {
			return errUpdate
		}
		fields := strings.Fields(line)
		tcp := len(fields) >= 8 && strings.EqualFold(fields[2], "tcp")
		if len(fields) < 8 || !(strings.EqualFold(fields[2], "udp") || tcp && p.network != nil && p.network.tcp != nil && p.network.tcp.role == viewerTCP) {
			return errUpdate
		}
		for i := 8; i < len(fields); i += 2 {
			if fields[i] == "ufrag" && (i+1 >= len(fields) || fields[i+1] != u.Generation) {
				return errUpdate
			}
		}
		c, e := ice.UnmarshalCandidate(line)
		if e != nil || c.Component() != 1 || c.Port() < 1 || c.Port() > 65535 {
			return errUpdate
		}
		if tcp && (c.TCPType() != ice.TCPTypePassive || c.Type() != ice.CandidateTypeHost || c.Port() < 1024) {
			return errUpdate
		}
		ip, e := netip.ParseAddr(c.Address())
		if e != nil || !ip.Unmap().IsGlobalUnicast() || ip.Zone() != "" {
			continue
		}
		batch[line] = true
		pending = append(pending, line)
	}
	// Reject a malformed tail before submitting any part of a snapshot.
	if len(pending) != 0 && p.direct.hasResolvedAddress() {
		if routes := p.holdDirectRoutes(); routes != nil {
			defer p.network.installingDirect.CompareAndSwap(routes, nil)
		}
	}
	for _, line := range pending {
		if e := p.pc.AddICECandidate(w.ICECandidateInit{Candidate: "candidate:" + line}); e != nil {
			return e
		}
		s.seen[line] = true
		s.applied++
		s.lastRemote = time.Now()
	}
	p.addTailnetCandidates(pending)
	if u.DirectLoopback {
		p.network.peerLoopbackReady.Store(true)
	}
	p.addDirectCandidates(p.direct.candidates(p.network, pending))
	s.remoteDone = u.Complete
	if u.Complete && p.network != nil {
		p.network.setDirectPending(false)
	}
	return nil
}

// The viewer stops polling only after a complete local set was sent and the
// matching response was accepted (not merely when local gathering finishes).
func (p *Link) ExchangeDone(sent string) bool {
	s := &p.updates
	s.Lock()
	defer s.Unlock()
	var u candidateUpdate
	return !p.updatesOpen() || s.remoteDone && json.Unmarshal([]byte(sent), &u) == nil && u.Complete
}

// Do not abandon checks while candidates are still arriving, the selected
// path is establishing DTLS, or the full discovery retry is already running.
func (p *Link) retryDiscovery() bool {
	if p.thorough || p.FirstPairAge() >= 0 || p.pc.ICEGatheringState() != w.ICEGatheringStateComplete {
		return false
	}
	p.updates.Lock()
	finished := p.updates.enabled && p.updates.remoteDone && time.Since(p.updates.lastRemote) > 750*time.Millisecond
	p.updates.Unlock()
	if !finished {
		return false
	}
	return retryCategory(p.FailureCategory())
}

func retryCategory(category string) bool {
	switch category {
	case "ice", "family", "noMap", "phoneMap", "hostMap":
		return true
	}
	return false
}

// ViewerReady has the same deadline as Ready. Only the initial viewer may
// advance to full discovery once both peers confirm no more addresses.
func (p *Link) ViewerReady(ms int) (ok bool) {
	defer func() {
		if ok {
			p.rememberPath()
		}
	}()
	if ms <= 3200 || p.thorough {
		return p.Ready(ms)
	}
	if p.Ready(2400) {
		return true
	}
	select {
	case <-p.done:
		return false
	default:
	}
	if !p.retryDiscovery() {
		return p.Ready(ms - 2400)
	}
	// No shared address family can form a pair with a closed candidate set.
	if p.FailureCategory() == "family" && p.retryDiscovery() {
		return false
	}
	if p.Ready(800) {
		return true
	}
	if p.retryDiscovery() {
		return false
	}
	return p.Ready(ms - 3200)
}
