package peer

import (
	"errors"
	"github.com/pion/ice/v4"
	w "github.com/pion/webrtc/v4"
	"net/netip"
	"strings"
	"sync"
)

// Validate on both sides of the binding. Never resolve user text as a host
// name. A carrier-range address by itself does not enable the mesh.
func ValidTailnetTarget(address string, port int) bool {
	ip, err := netip.ParseAddr(address)
	return err == nil && ip.Zone() == "" && !ip.Is4In6() && overlayAddress(ip) &&
		(port == 0 || port >= 1 && port <= 65535)
}

type tailnetTarget struct {
	sync.Mutex
	ip   netip.Addr
	port int
	sent map[int]bool
}

// SetTailnetTarget belongs to a single paired viewer offer. Port zero uses
// only UDP host ports from this answer, including late trickle updates.
func (p *Link) SetTailnetTarget(address string, port int) error {
	if p.privateOnly {
		return errors.New("private relay only")
	}
	if !ValidTailnetTarget(address, port) || p.offered.Load() {
		return errors.New("invalid tailnet target")
	}
	t := &p.manual
	t.Lock()
	defer t.Unlock()
	t.ip = netip.MustParseAddr(address)
	t.port = port
	t.sent = make(map[int]bool)
	return nil
}

func (t *tailnetTarget) candidates(network *routeNet, lines []string) []string {
	t.Lock()
	defer t.Unlock()
	if !t.ip.IsValid() || network == nil || network.overlay[t.ip] {
		return nil
	}
	available := false
	for ip := range network.overlay {
		if ip.Is4() == t.ip.Is4() {
			available = true
			break
		}
	}
	if !available {
		return nil
	}
	ports := []int{}
	if t.port != 0 {
		ports = append(ports, t.port)
	}
	for _, line := range lines {
		f := strings.Fields(line)
		if len(f) < 8 || !strings.EqualFold(f[2], "udp") || f[7] != "host" || f[1] != "1" {
			continue
		}
		c, err := ice.UnmarshalCandidate(line)
		if err != nil || c.Port() < 1 || c.Port() > 65535 {
			continue
		}
		ip, err := netip.ParseAddr(c.Address())
		if err != nil || ip.Zone() != "" || ip.Is4() != t.ip.Is4() {
			continue
		}
		if ip == t.ip {
			t.sent[c.Port()] = true
			continue
		}
		if t.port == 0 && ip.IsPrivate() && !overlayAddress(ip) {
			ports = append(ports, c.Port())
		}
	}
	var out []string
	for _, port := range ports {
		if t.sent[port] || len(t.sent) >= 6 {
			continue
		}
		c, err := ice.NewCandidateHost(&ice.CandidateHostConfig{Network: "udp", Address: t.ip.String(), Port: port, Component: 1, Foundation: "sharktail"})
		if err != nil {
			continue
		}
		out = append(out, c.Marshal())
		t.sent[port] = true
	}
	return out
}

func (p *Link) addTailnetCandidates(lines []string) {
	for _, line := range p.manual.candidates(p.network, lines) {
		// An optional hint must never prevent the negotiated paths from working.
		_ = p.pc.AddICECandidate(w.ICECandidateInit{Candidate: "candidate:" + line})
	}
}

// Limit locally injected hints to a known overlay source. Never emit their
// connectivity checks onto cellular or ordinary LAN interfaces.
func (r *routeNet) AllowICEPair(local, foundation string) bool {
	if foundation != "sharktail" {
		return true
	}
	ip, err := netip.ParseAddr(local)
	return err == nil && r.overlay[ip.Unmap()]
}
