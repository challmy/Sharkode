package peer

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v4"
	w "github.com/pion/webrtc/v4"
)

const (
	directFoundation   = "sharkdirect"
	directDNSDeadline  = 700 * time.Millisecond
	directIPsPerFamily = 2
	directPortsPerIP   = 4
)

var surgeSynthetic6 = netip.MustParsePrefix("fd00:6152::/32")

func usableDirectIP(ip netip.Addr) bool {
	return ip.Zone() == "" && ip.IsGlobalUnicast() && ip != service4 && ip != service6
}

func lanDirectIP(ip netip.Addr) bool {
	return ip.IsPrivate() && !overlayAddress(ip) && !surgeSynthetic6.Contains(ip)
}

// ValidDirectTarget validates a local IP or FQDN without sending a query.
// Port zero selects an applicable port advertised by the paired peer.
func ValidDirectTarget(address string, port int) bool {
	if port < 0 || port > 65535 {
		return false
	}
	if ip, err := netip.ParseAddr(address); err == nil {
		return usableDirectIP(ip.Unmap())
	}
	name := strings.TrimSuffix(address, ".")
	if len(name) > 253 || !strings.Contains(name, ".") {
		return false
	}
	var hasLetter bool
	for _, label := range strings.Split(name, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		hasLetter = false
		for _, c := range label {
			switch {
			case c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z':
				hasLetter = true
			case c >= '0' && c <= '9' || c == '-':
			default:
				return false
			}
		}
	}
	// A numeric final label could be a malformed IPv4 literal.
	return hasLetter
}

type directTarget struct {
	sync.Mutex
	address    string
	port       int
	lookup     func(context.Context, string, string) ([]netip.Addr, error)
	lookupDone chan struct{}
	addresses  []netip.Addr
	added      map[netip.AddrPort]bool
}

func (t *directTarget) usesManualPort() bool {
	t.Lock()
	defer t.Unlock()
	return t.port != 0
}

func (t *directTarget) listenerRequest(network *routeNet) string {
	t.Lock()
	defer t.Unlock()
	if t.port != 0 {
		return directPortAttribute
	}
	if t.address == "" || !network.supportsSystemDirect() {
		return ""
	}
	// DNS can still be in flight at offer time. Only use the confirmation
	// for a VPN address, never to infer a public DDNS port mapping.
	if ip, err := netip.ParseAddr(t.address); err == nil && !vpnDirectIP(ip.Unmap()) {
		return ""
	}
	return directLoopbackAttribute
}

func vpnDirectIP(ip netip.Addr) bool {
	return overlayAddress(ip) || synthetic4.Contains(ip) || surgeSynthetic6.Contains(ip)
}

func (t *directTarget) hasResolvedAddress() bool {
	t.Lock()
	defer t.Unlock()
	return len(t.addresses) != 0
}

// SetDirectTarget sets a local hint for a single paired viewer offer.
func (p *Link) SetDirectTarget(address string, port int) error {
	if p.privateOnly {
		return errors.New("private relay only")
	}
	if !ValidDirectTarget(address, port) {
		return errors.New("invalid direct target")
	}
	t := &p.direct
	t.Lock()
	defer t.Unlock()
	if p.offered.Load() || t.lookupDone != nil {
		return errors.New("offer already consumed")
	}
	t.address, t.port = address, port
	t.addresses = nil
	if ip, err := netip.ParseAddr(address); err == nil {
		t.addresses = []netip.Addr{ip.Unmap()}
	}
	return nil
}

func (p *Link) startDirectLookup() {
	t := &p.direct
	t.Lock()
	defer t.Unlock()
	if t.address == "" || len(t.addresses) != 0 || t.lookupDone != nil {
		return
	}
	done := make(chan struct{})
	t.lookupDone = done
	lookup := t.lookup
	if lookup == nil {
		lookup = net.DefaultResolver.LookupNetIP
	}
	name := strings.ToLower(strings.TrimSuffix(t.address, ".")) + "."
	ctx, cancel := context.WithTimeout(context.Background(), directDNSDeadline)
	go func() {
		defer cancel()
		defer close(done)
		ips, err := lookup(ctx, "ip", name)
		if err != nil || ctx.Err() != nil {
			return
		}
		t.Lock()
		t.addresses = boundedDirectIPs(ips)
		t.Unlock()
	}()
}

func boundedDirectIPs(ips []netip.Addr) []netip.Addr {
	seen := make(map[netip.Addr]bool)
	var result []netip.Addr
	var counts [2]int
	for _, ip := range ips {
		ip = ip.Unmap()
		if !usableDirectIP(ip) || seen[ip] {
			continue
		}
		family := 0
		if ip.Is6() {
			family = 1
		}
		if counts[family] >= directIPsPerFamily {
			continue
		}
		counts[family]++
		result = append(result, ip)
		seen[ip] = true
		if len(result) == len(counts)*directIPsPerFamily {
			break
		}
	}
	return result
}

func (p *Link) finishDirectLookup() {
	t := &p.direct
	t.Lock()
	done := t.lookupDone
	t.Unlock()
	if done == nil {
		return
	}
	select {
	case <-done:
	case <-p.done:
	}
}

func directUDPPorts(lines []string) (exact map[netip.AddrPort]bool, lan []netip.AddrPort) {
	exact = make(map[netip.AddrPort]bool)
	for _, line := range lines {
		c, err := ice.UnmarshalCandidate(line)
		if err != nil || !c.NetworkType().IsUDP() || c.Component() != 1 ||
			c.Port() < 1 || c.Port() > 65535 || (c.Type() != ice.CandidateTypeHost && c.Type() != ice.CandidateTypeServerReflexive) {
			continue
		}
		ip, err := netip.ParseAddr(c.Address())
		if err != nil || !usableDirectIP(ip.Unmap()) {
			continue
		}
		end := netip.AddrPortFrom(ip.Unmap(), uint16(c.Port()))
		if !exact[end] && c.Type() == ice.CandidateTypeHost && lanDirectIP(end.Addr()) {
			lan = append(lan, end)
		}
		exact[end] = true
	}
	return exact, lan
}

func (t *directTarget) candidates(network *routeNet, lines []string) []string {
	t.Lock()
	defer t.Unlock()
	if len(t.addresses) == 0 || network == nil {
		return nil
	}
	if t.added == nil {
		t.added = make(map[netip.AddrPort]bool)
	}
	exact, lan := directUDPPorts(lines)
	var out []string
	for _, ip := range t.addresses {
		// Matching endpoints already have remote ICE candidates even if
		// earlier LAN guesses used the probe quota.
		for end := range exact {
			if end.Addr() == ip && (t.port == 0 || int(end.Port()) == t.port) {
				network.recordDirectEndpoint(end)
			}
		}
		ports := make([]uint16, 0, directPortsPerIP)
		switch {
		case t.port != 0:
			ports = append(ports, uint16(t.port))
		case vpnDirectIP(ip) && network.peerLoopbackReady.Load() && network.supportsSystemDirect():
			ports = append(ports, directHostPort)
		case lanDirectIP(ip):
			for _, end := range lan {
				if end.Addr().Is4() == ip.Is4() {
					ports = append(ports, end.Port())
				}
			}
		}
		count := 0
		for end := range t.added {
			if end.Addr() == ip {
				count++
			}
		}
		for _, port := range ports {
			if count == directPortsPerIP {
				break
			}
			end := netip.AddrPortFrom(ip, port)
			if exact[end] || t.added[end] {
				continue
			}
			c, err := ice.NewCandidateHost(&ice.CandidateHostConfig{Network: "udp", Address: ip.String(), Port: int(port), Component: 1, Foundation: directFoundation})
			if err == nil {
				out = append(out, c.Marshal())
				t.added[end] = true
				network.recordDirectEndpoint(end)
				count++
			}
		}
	}
	return out
}

func (p *Link) addDirectCandidates(lines []string) {
	for _, line := range lines {
		// Failure of an optional address never disables a negotiated path.
		_ = p.pc.AddICECandidate(w.ICECandidateInit{Candidate: "candidate:" + line})
	}
}

// CheckDirectTarget checks address resolution only. ICE validates the paired host.
func CheckDirectTarget(address string, port int) string {
	if !ValidDirectTarget(address, port) {
		return "invalid"
	}
	ips := []netip.Addr{}
	if ip, e := netip.ParseAddr(address); e == nil {
		ips = append(ips, ip.Unmap())
	} else {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		ips, _ = net.DefaultResolver.LookupNetIP(ctx, "ip", address)
	}
	var v4, v6 bool
	for _, ip := range boundedDirectIPs(ips) {
		if ip.Is4() {
			v4 = true
		} else {
			v6 = true
		}
	}
	switch {
	case v4 && v6:
		return "IPv4 + IPv6"
	case v4:
		return "IPv4"
	case v6:
		return "IPv6"
	}
	return "unresolved"
}
