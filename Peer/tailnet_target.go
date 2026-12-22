package peer

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v4"
	w "github.com/pion/webrtc/v4"
)

const (
	manualDNSWait      = 900 * time.Millisecond
	manualIPsPerFamily = 2
	manualPortsPerIP   = 6
)

// ValidTailnetTarget checks the input without DNS. Existing literal targets
// must still belong to the recognized tailnet ranges.
func ValidTailnetTarget(address string, port int) bool {
	if port < 0 || port > 65535 {
		return false
	}
	if ip, err := netip.ParseAddr(address); err == nil {
		return ip.Zone() == "" && !ip.Is4In6() && overlayAddress(ip)
	}
	return validTargetDomain(address)
}

func validTargetDomain(address string) bool {
	name := strings.TrimSuffix(address, ".")
	if len(name) > 253 || !strings.Contains(name, ".") {
		return false
	}
	labels := strings.Split(name, ".")
	var hasLetter bool
	for _, label := range labels {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		hasLetter = false
		for _, c := range label {
			switch {
			case 'a' <= c && c <= 'z' || 'A' <= c && c <= 'Z':
				hasLetter = true
			case '0' <= c && c <= '9' || c == '-':
			default:
				return false
			}
		}
	}
	// Reject numeric final labels, including alternate spellings of IPv4.
	return hasLetter
}

type tailnetLookup func(context.Context, string, string) ([]netip.Addr, error)

// CheckTailnetTarget checks a proposed setting. An empty result means it is
// usable. The app calls this off the UI thread. No addresses are persisted.
func CheckTailnetTarget(address string, port int) string {
	_, issue := resolveTailnetTarget(context.Background(), address, port, systemTailnetLookup)
	return issue
}

func systemTailnetLookup(ctx context.Context, family, name string) ([]netip.Addr, error) {
	// Go uses the Darwin getaddrinfo resolver on iOS with the normal mobile
	// build, so VPN and scoped system DNS apply. Do not supply a DNS dialer.
	return net.DefaultResolver.LookupNetIP(ctx, family, name)
}

func resolveTailnetTarget(ctx context.Context, address string, port int, lookup tailnetLookup) ([]netip.Addr, string) {
	if port < 0 || port > 65535 {
		return nil, "invalid-port"
	}
	if !ValidTailnetTarget(address, port) {
		return nil, "invalid-address"
	}
	if ip, err := netip.ParseAddr(address); err == nil {
		return []netip.Addr{ip}, ""
	}
	name := strings.ToLower(strings.TrimSuffix(address, "."))
	ctx, cancel := context.WithTimeout(ctx, manualDNSWait)
	defer cancel()
	ips, err := lookup(ctx, "ip", name+".")
	if err != nil || ctx.Err() != nil || len(ips) == 0 {
		return nil, "dns-failed"
	}

	// Prefer tailnet results within each family. Only ordinary domains may add
	// public endpoints, and only when the user specified the reachable UDP port.
	magic := strings.HasSuffix(name, ".ts.net")
	seen := make(map[netip.Addr]bool)
	var result []netip.Addr
	var v4, v6 int
	publicWithoutPort := false
	for _, mesh := range []bool{true, false} {
		for _, ip := range ips {
			ip = ip.Unmap()
			if seen[ip] || ip.Zone() != "" || overlayAddress(ip) != mesh {
				continue
			}
			if !mesh {
				if magic || !publicMapping(ip) {
					continue
				}
				if port == 0 {
					publicWithoutPort = true
					continue
				}
			}
			count := &v6
			if ip.Is4() {
				count = &v4
			}
			if *count < manualIPsPerFamily {
				(*count)++
				seen[ip] = true
				result = append(result, ip)
			}
		}
	}
	if len(result) != 0 {
		return result, ""
	}
	if publicWithoutPort {
		return nil, "port-required"
	}
	return nil, "no-tailnet-address"
}

type tailnetTarget struct {
	sync.Mutex
	address   string
	port      int
	addresses []netip.Addr
	lookup    tailnetLookup
	started   bool
	observed  []netip.AddrPort
	sent      map[netip.AddrPort]bool
}

// SetTailnetTarget belongs to one paired viewer offer. Port zero uses only
// UDP host ports from that answer, including late trickle updates.
func (p *Link) SetTailnetTarget(address string, port int) error {
	if !ValidTailnetTarget(address, port) {
		return errors.New("invalid tailnet target")
	}
	t := &p.manual
	t.Lock()
	defer t.Unlock()
	if p.offered.Load() || t.started {
		return errors.New("offer already consumed")
	}
	t.address, t.port = address, port
	t.addresses, t.observed = nil, nil
	t.sent = make(map[netip.AddrPort]bool)
	if ip, err := netip.ParseAddr(address); err == nil {
		t.addresses = []netip.Addr{ip}
	}
	if p.network != nil {
		p.network.enableManualSystemTunnel()
	}
	return nil
}

func (p *Link) resolveTailnetHint() {
	t := &p.manual
	t.Lock()
	if t.started || t.address == "" || len(t.addresses) != 0 {
		t.Unlock()
		return
	}
	t.started = true
	address, port, lookup := t.address, t.port, t.lookup
	t.Unlock()
	if lookup == nil {
		lookup = systemTailnetLookup
	}
	go func() {
		ips, _ := resolveTailnetTarget(context.Background(), address, port, lookup)
		if len(ips) == 0 {
			return
		}
		t.Lock()
		t.addresses = ips
		t.Unlock()
		p.addTailnetCandidates(nil)
	}()
}

// Keep the bounded answer snapshot while DNS runs, including ports received
// by trickle before the result. An optional hint never blocks other ICE paths.
func (t *tailnetTarget) candidates(network *routeNet, lines []string) []string {
	t.Lock()
	defer t.Unlock()
	if t.address == "" || network == nil {
		return nil
	}
	for _, line := range lines {
		if len(t.observed) >= maxUpdates {
			break
		}
		f := strings.Fields(line)
		if len(f) < 8 || !strings.EqualFold(f[2], "udp") || f[7] != "host" || f[1] != "1" {
			continue
		}
		c, err := ice.UnmarshalCandidate(line)
		if err != nil || c.Port() < 1 || c.Port() > 65535 {
			continue
		}
		ip, err := netip.ParseAddr(c.Address())
		if err == nil && ip.Zone() == "" && !ip.Is4In6() {
			end := netip.AddrPortFrom(ip, uint16(c.Port()))
			if !slices.Contains(t.observed, end) {
				t.observed = append(t.observed, end)
			}
		}
	}
	var out []string
	for _, ip := range t.addresses {
		foundation := "sharktail"
		mesh := overlayAddress(ip)
		if !mesh {
			foundation = "sharkpublic"
		}
		for _, port := range t.portsForAddress(ip) {
			end := netip.AddrPortFrom(ip, port)
			if t.sent[end] {
				continue
			}
			if mesh && !network.allowManualMeshTarget(end) {
				continue
			}
			c, err := ice.NewCandidateHost(&ice.CandidateHostConfig{Network: "udp", Address: ip.String(), Port: int(port), Component: 1, Foundation: foundation})
			if err == nil {
				t.sent[end] = true
				out = append(out, c.Marshal())
			}
		}
	}
	return out
}

func (t *tailnetTarget) portsForAddress(ip netip.Addr) []uint16 {
	if t.port != 0 {
		return []uint16{uint16(t.port)}
	}
	if !overlayAddress(ip) {
		return nil
	}
	var ports []uint16
	for _, end := range t.observed {
		addr := end.Addr()
		if addr.Is4() == ip.Is4() && (addr == ip || addr.IsPrivate() && !overlayAddress(addr)) &&
			!slices.Contains(ports, end.Port()) {
			ports = append(ports, end.Port())
			if len(ports) == manualPortsPerIP {
				break
			}
		}
	}
	return ports
}

func (p *Link) addTailnetCandidates(lines []string) {
	select {
	case <-p.done:
		return
	default:
	}
	for _, line := range p.manual.candidates(p.network, lines) {
		_ = p.pc.AddICECandidate(w.ICECandidateInit{Candidate: "candidate:" + line})
	}
}
