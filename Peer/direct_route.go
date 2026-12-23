package peer

import (
	"net"
	"net/netip"
	"slices"

	"github.com/pion/transport/v5"
)

const directLoopbackAttribute = "a=x-sharkode-direct-loopback:1\r\n"

func (r *routeNet) MergeICEHints(first, second string) bool {
	return r.hasDirect.Load() && len(r.overlay) != 0 &&
		(first == directFoundation && second == "sharktail" ||
			first == "sharktail" && second == directFoundation)
}

// The peer learns these private transport addresses only through authenticated checks.
func (r *routeNet) GatherLocalOnlyUDP(ufrag string, add func(net.PacketConn) bool) {
	if conn := r.directLoopbackUDP(ufrag); conn != nil {
		r.directLoopbackReady.Store(add(conn))
	}
	if !r.supportsSystemDirect() {
		return
	}
	r.directSetup.Lock()
	defer r.directSetup.Unlock()
	r.addSystemUDP = add
	// A trickled answer can arrive before local gathering starts.
	r.directEndpoints.Range(func(key, _ any) bool {
		end := key.(netip.AddrPort)
		r.directEndpoints.Store(end, r.addSystemEndpoint(end))
		return true
	})
}

func (r *routeNet) supportsSystemDirect() bool {
	n, ok := r.Net.(interface{ supportsSystemDirect() bool })
	return ok && n.supportsSystemDirect()
}

// Pion may start checking advertised candidates during SetRemoteDescription
// or AddICECandidate. Hold matching probes until this batch is registered.
type pendingDirectRoutes struct {
	addresses []netip.Addr
	port      int
}

func (p *Link) holdDirectRoutes() *pendingDirectRoutes {
	if !p.network.supportsSystemDirect() {
		return nil
	}
	t := &p.direct
	t.Lock()
	match := &pendingDirectRoutes{addresses: t.addresses, port: t.port}
	t.Unlock()
	p.network.installingDirect.Store(match)
	return match
}

// Only ordinary probes to the same UDP endpoint wait for the system route.
// An independent embedded Mesh path can run concurrently.
func (r *routeNet) PreferSystemUDP(local, remote netip.AddrPort) bool {
	// Read the batch first: once it is cleared the endpoint table is complete.
	pending := r.installingDirect.Load()
	if (pending == nil && !r.hasDirect.Load()) || !vpnDirectIP(remote.Addr()) || r.owned[local.Addr()] {
		return false
	}
	if system, ok := r.directEndpoints.Load(remote); ok {
		return system == true
	}
	return pending != nil && (pending.port == 0 || pending.port == int(remote.Port())) &&
		slices.Contains(pending.addresses, remote.Addr())
}

// A slow tunnel must not cause the same check to bypass the VPN. When iOS
// picked a regular interface, keep the other interfaces as fallbacks.
func (r *routeNet) AllowUDPBackup(primary, backup netip.Addr) bool {
	return !r.tunnels[primary] || r.tunnels[backup]
}

func (r *routeNet) directSourceAllowed(local, remote netip.Addr) bool {
	if r.owned[local] {
		return false
	}
	return !r.overlay[local] || (r.supportsSystemDirect() && overlayAddress(remote))
}

// Dialing a numeric endpoint with no local address lets iOS select the source
// and VPN. A connected UDP socket admits packets only from that endpoint.
func (r *routeNet) addSystemEndpoint(end netip.AddrPort) bool {
	ip := end.Addr()
	if r.addSystemUDP == nil || !vpnDirectIP(ip) || r.systemAttempts[ip] >= directPortsPerIP {
		return false
	}
	// Exact endpoints in a peer's answer can outnumber our injected probes.
	// Bound socket creation across the answer and all subsequent updates.
	if r.systemAttempts == nil {
		r.systemAttempts = make(map[netip.Addr]int)
	}
	r.systemAttempts[ip]++
	family := "udp4"
	if ip.Is6() {
		family = "udp6"
	}
	conn, err := r.Net.DialUDP(family, nil, net.UDPAddrFromAddrPort(end))
	if err != nil {
		return false
	}
	addr, ok := conn.LocalAddr().(*net.UDPAddr)
	if !ok {
		_ = conn.Close()
		return false
	}
	local := addr.AddrPort().Addr().Unmap()
	if !usableDirectIP(local) || !r.directSourceAllowed(local, ip) {
		_ = conn.Close()
		return false
	}
	return r.addSystemUDP(systemDirectConn{conn, end})
}

type systemDirectConn struct {
	transport.UDPConn
	target netip.AddrPort
}

func (c systemDirectConn) AllowRemoteUDP(remote netip.AddrPort, foundation string) bool {
	return foundation != "sharktail" && remote == c.target
}

func (c systemDirectConn) WriteTo(data []byte, dst net.Addr) (int, error) {
	remote, ok := dst.(*net.UDPAddr)
	if !ok || remote.AddrPort() != c.target {
		return 0, net.InvalidAddrError("unexpected direct endpoint")
	}
	return c.Write(data)
}
