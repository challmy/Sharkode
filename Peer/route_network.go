package peer

import (
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/transport/v5"
)

var (
	errNonMeshDestination = errors.New("not a mesh destination")
	tail6                 = netip.MustParsePrefix("fd7a:115c:a1e0::/48")
	synthetic4            = netip.MustParsePrefix("198.18.0.0/15")
	shared4               = netip.MustParsePrefix("100.64.0.0/10")
	service4              = netip.MustParseAddr("100.100.100.100")
	service6              = netip.MustParseAddr("fd7a:115c:a1e0::53")
)

func overlayAddress(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip != service4 && ip != service6 && (tail6.Contains(ip) || shared4.Contains(ip))
}

func interfaceIP(addr net.Addr) netip.Addr {
	var ip net.IP
	switch a := addr.(type) {
	case *net.IPNet:
		ip = a.IP
	case *net.IPAddr:
		ip = a.IP
	}
	v, _ := netip.AddrFromSlice(ip)
	return v.Unmap()
}

// Use the same interface snapshot Pion uses (including anet on Android).
// A carrier's 100.64/10 address alone is not proof of a private mesh.
type routeNet struct {
	cellular bool
	fullHost bool
	tcp      *tcpScope
	hint     routeHint
	lease    *portSession
	transport.Net
	*pathPlanner
	interfaces []*transport.Interface
	overlay    map[netip.Addr]bool
	embedded   tailnetOverlay
	owned      map[netip.Addr]bool
	preference string
	primary    string

	lookups      sync.Map
	systemTunnel manualSystemTunnel
}

type manualSystemTunnel struct {
	interfaces []*transport.Interface
	sources    map[netip.Addr]bool
	enabled    atomic.Bool
	matched    atomic.Bool
	routes     sync.Map // Remote AddrPort to the source chosen by the OS.
}

// Gathering runs once per interface. Share each family lookup within this
// link only. A blocked system resolver must not outlive the exchange budget
// on the critical path, even after repeated network changes.
var resolverSlots = make(chan struct{}, 32)

func (r *routeNet) ResolveUDPAddr(network, address string) (*net.UDPAddr, error) {
	if r.primary == "" || (network != "udp4" && network != "udp6") ||
		!(address == primaryDNS && r.primary == "stun:"+primaryDNS || address == "stun.l.google.com:19302" || address == "stun.cloudflare.com:3478") {
		return r.Net.ResolveUDPAddr(network, address)
	}
	lookup, _ := r.lookups.LoadOrStore(network+"/"+address, sync.OnceValues(func() (*net.UDPAddr, error) {
		return r.resolveDiscovery(network, address)
	}))
	addr, err := lookup.(func() (*net.UDPAddr, error))()
	if addr == nil {
		return nil, err
	}
	return &net.UDPAddr{IP: append(net.IP(nil), addr.IP...), Port: addr.Port, Zone: addr.Zone}, err
}

func (r *routeNet) resolveDiscovery(network, address string) (*net.UDPAddr, error) {
	type result struct {
		addr *net.UDPAddr
		err  error
	}
	reply := make(chan result, 1)
	base := r.Net
	budget := 900 * time.Millisecond
	if network == "udp4" && address == primaryDNS {
		budget = 350 * time.Millisecond
		if r.cellular {
			budget = 160 * time.Millisecond
		}
	}
	timer := time.NewTimer(budget)
	defer timer.Stop()
	var err error = &net.DNSError{Name: address, IsTimeout: true, IsTemporary: true}
	select {
	case resolverSlots <- struct{}{}:
		go func() {
			defer func() { <-resolverSlots }()
			addr, e := base.ResolveUDPAddr(network, address)
			reply <- result{addr, e}
		}()
		select {
		case got := <-reply:
			if got.err == nil {
				// Some proxy DNS resolvers hand out benchmarking addresses for
				// domains. Keep OS routing, but use our known UDP endpoint.
				if network == "udp4" && address == primaryDNS && got.addr != nil && (synthetic4.Contains(got.addr.AddrPort().Addr().Unmap()) || (r.fullHost || r.cellular) && !publicMapping(got.addr.AddrPort().Addr())) {
					return base.ResolveUDPAddr(network, primaryIPv4)
				}
				return got.addr, nil
			}
			err = got.err
		case <-timer.C:
		}
	default:
	}
	var dns *net.DNSError
	if network == "udp4" && address == primaryDNS && errors.As(err, &dns) && !dns.IsNotFound && (dns.IsTimeout || dns.IsTemporary) {
		return base.ResolveUDPAddr(network, primaryIPv4)
	}
	return nil, err
}

// If a router grants exactly one mapping, only that same socket can
// prove it. A separate successful STUN candidate on another port is not proof.
// Only use an existing full-discovery endpoint. No peer-provided destinations.
func (r *routeNet) MappingWitness() *net.UDPAddr {
	if !r.fullHost || r.lease == nil || r.lease.initial || r.lease.ctx.Err() != nil {
		return nil
	}
	for _, name := range []string{"stun.cloudflare.com:3478", "stun.l.google.com:19302"} {
		addr, e := r.ResolveUDPAddr("udp4", name)
		if e == nil && addr != nil && addr.AddrPort().Addr().Unmap().Is4() && publicMapping(addr.AddrPort().Addr()) {
			return addr
		}
	}
	return nil
}

// Only the locally configured primary may use the shorter retransmit interval.
// Never opt in secondary STUN servers or custom endpoints even during full discovery.
func (r *routeNet) ShortSTUNRetry(uri string) bool {
	return r.primary != "" && (uri == r.primary || uri == "stun:"+primaryIPv6)
}

// Preserve checks through brief outages on both initial and retry links.
func (r *routeNet) PaceInitialChecks() bool { return r.primary != "" }

// Keep family filters for a full retry, but a specific cellular context
// must not accidentally enable contexts 10 through 19 when selecting 1.
func matchesInterface(name, prefix string) bool {
	if exact, ok := strings.CutPrefix(prefix, "="); ok {
		return name == exact
	}
	if strings.HasPrefix(prefix, "pdp_ip") && len(prefix) > len("pdp_ip") {
		return name == prefix
	}
	return strings.HasPrefix(name, prefix)
}

// Collect split address records before classifying an overlay. Deduplicate
// only within the same adapter, never across distinct routes or IP families.
func linkInterfaces(all []*transport.Interface, prefix string) []*transport.Interface {
	type adapter struct {
		index int
		name  string
	}
	type snapshot struct {
		iface *transport.Interface
		seen  map[netip.Addr]bool
	}
	groups := make(map[adapter]snapshot)
	var result []*transport.Interface
	for _, iface := range all {
		if iface == nil || iface.Flags&net.FlagUp == 0 || !matchesInterface(iface.Name, prefix) {
			continue
		}
		key := adapter{iface.Index, iface.Name}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		g, ok := groups[key]
		if !ok {
			g = snapshot{transport.NewInterface(iface.Interface), make(map[netip.Addr]bool)}
			groups[key] = g
			result = append(result, g.iface)
		}
		for _, addr := range addrs {
			ip := interfaceIP(addr)
			if ip.IsValid() {
				if g.seen[ip] {
					continue
				}
				g.seen[ip] = true
			}
			g.iface.AddAddress(addr)
		}
	}
	return result
}

func networkForLink(base transport.Net, prefix string, policy *pathPlanner) (*routeNet, error) {
	all, err := base.Interfaces()
	if err != nil {
		return nil, err
	}
	r := &routeNet{Net: base, pathPlanner: policy, overlay: make(map[netip.Addr]bool)}
	if prefix == "" {
		node := currentOverlay()
		if iface := tailnetInterface(node); iface != nil {
			r.embedded, r.owned = node, make(map[netip.Addr]bool)
			addrs, _ := iface.Addrs()
			for _, addr := range addrs {
				ip := interfaceIP(addr)
				r.owned[ip], r.overlay[ip] = true, true
			}
			r.interfaces = append(r.interfaces, iface)
		}
	}
	var tunnels []*transport.Interface
	for _, iface := range linkInterfaces(all, prefix) {
		name := strings.ToLower(iface.Name)
		if strings.HasPrefix(name, "awdl") || strings.HasPrefix(name, "llw") {
			continue
		}
		named := name == "tailscale" || name == "tailscale0"
		appleTunnel := strings.HasPrefix(name, "utun")
		if appleTunnel && prefix == "" {
			tunnels = append(tunnels, iface)
		}
		if !named && !appleTunnel && !strings.HasPrefix(name, "tun") {
			r.interfaces = append(r.interfaces, iface)
			continue
		}
		addrs, _ := iface.Addrs()
		mesh := named
		for _, addr := range addrs {
			ip := interfaceIP(addr)
			if tail6.Contains(ip) && overlayAddress(ip) {
				mesh = true
			}
		}
		if !mesh {
			// Preserve existing Android VPN and explicit diagnostic bindings.
			if !appleTunnel || prefix != "" {
				r.interfaces = append(r.interfaces, iface)
			}
			continue
		}
		filtered := transport.NewInterface(iface.Interface)
		for _, addr := range addrs {
			ip := interfaceIP(addr)
			if overlayAddress(ip) && !r.owned[ip] {
				filtered.AddAddress(addr)
				r.overlay[ip] = true
			}
		}
		if addresses, _ := filtered.Addrs(); len(addresses) > 0 {
			r.interfaces = append(r.interfaces, filtered)
		}
	}
	r.systemTunnel.collect(tunnels, r.interfaces)
	return r, nil
}

func (t *manualSystemTunnel) collect(tunnels, known []*transport.Interface) {
	if len(tunnels) == 0 {
		return
	}
	used := make(map[netip.Addr]bool)
	for _, iface := range known {
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			used[interfaceIP(addr)] = true
		}
	}
	t.sources = make(map[netip.Addr]bool)
	for _, iface := range tunnels {
		candidate := transport.NewInterface(iface.Interface)
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			ip := interfaceIP(addr)
			if ip.IsGlobalUnicast() && ip != service4 && ip != service6 && !used[ip] && !t.sources[ip] {
				t.sources[ip] = true
				candidate.AddAddress(addr)
			}
		}
		if addrs, _ := candidate.Addrs(); len(addrs) != 0 {
			t.interfaces = append(t.interfaces, candidate)
		}
	}
}

func (r *routeNet) enableManualSystemTunnel() {
	r.systemTunnel.enabled.Store(true)
}

func (r *routeNet) Interfaces() ([]*transport.Interface, error) {
	if r.systemTunnel.enabled.Load() && len(r.systemTunnel.interfaces) != 0 {
		interfaces := append([]*transport.Interface(nil), r.interfaces...)
		return append(interfaces, r.systemTunnel.interfaces...), nil
	}
	return r.interfaces, nil
}

func (r *routeNet) allowManualMeshTarget(remote netip.AddrPort) bool {
	dst := remote.Addr().Unmap()
	if remote.Port() == 0 || !overlayAddress(dst) || r.overlay[dst] || r.systemTunnel.sources[dst] {
		return false
	}
	if r.systemTunnel.enabled.Load() && len(r.systemTunnel.sources) != 0 {
		remote = netip.AddrPortFrom(dst, remote.Port())
		if source, ok := r.systemTunnel.routes.Load(remote); ok {
			if source.(netip.Addr).IsValid() {
				return true
			}
		} else {
			source := r.systemTunnelSource(remote)
			r.systemTunnel.routes.Store(remote, source)
			if source.IsValid() {
				r.systemTunnel.matched.Store(true)
				return true
			}
		}
	}
	for local := range r.overlay {
		if local.Is4() == dst.Is4() {
			return true
		}
	}
	return false
}

// UDP connect asks the OS for a source on the route to this numeric endpoint.
// It sends no datagram. An unrecognized utun may offer a synthetic address
// even though the VPN routes packets to real Tailnet addresses.
func (r *routeNet) systemTunnelSource(remote netip.AddrPort) netip.Addr {
	network := "udp6"
	if remote.Addr().Is4() {
		network = "udp4"
	}
	conn, err := r.Net.DialUDP(network, nil, net.UDPAddrFromAddrPort(remote))
	if err != nil {
		return netip.Addr{}
	}
	defer conn.Close()
	if addr, ok := conn.LocalAddr().(*net.UDPAddr); ok {
		local := addr.AddrPort().Addr().Unmap()
		if r.systemTunnel.sources[local] && local.Is4() == remote.Addr().Is4() {
			return local
		}
	}
	return netip.Addr{}
}

func (t *manualSystemTunnel) routesTo(local, remote netip.Addr) bool {
	if !t.sources[local] {
		return false
	}
	found := false
	t.routes.Range(func(key, value any) bool {
		found = key.(netip.AddrPort).Addr() == remote && value.(netip.Addr) == local
		return !found
	})
	return found
}

func (r *routeNet) meshPair(local, remote netip.Addr) bool {
	local, remote = local.Unmap(), remote.Unmap()
	return local.Is4() == remote.Is4() && overlayAddress(remote) &&
		(r.overlay[local] || r.systemTunnel.routesTo(local, remote))
}

func (t *manualSystemTunnel) allows(local netip.Addr, remote netip.AddrPort) bool {
	source, ok := t.routes.Load(netip.AddrPortFrom(remote.Addr().Unmap(), remote.Port()))
	return ok && source == local
}

func (r *routeNet) AllowICEPair(local, remote string, port int, foundation string) bool {
	src, _ := netip.ParseAddr(local)
	dst, _ := netip.ParseAddr(remote)
	src, dst = src.Unmap(), dst.Unmap()
	if r.systemTunnel.enabled.Load() && r.systemTunnel.sources[src] {
		return foundation != "sharkpublic" && port > 0 && port <= 65535 &&
			r.systemTunnel.allows(src, netip.AddrPortFrom(dst, uint16(port)))
	}
	switch foundation {
	case "sharktail":
		return r.meshPair(src, dst)
	case "sharkpublic":
		return !r.overlay[src]
	}
	return true
}

// Do not send public STUN discovery or ordinary LAN probes from a mesh address.
type meshSocket struct{ transport.UDPConn }

func (c meshSocket) WriteTo(b []byte, dst net.Addr) (int, error) {
	u, ok := dst.(*net.UDPAddr)
	if !ok || !overlayAddress(u.AddrPort().Addr()) {
		return 0, errNonMeshDestination
	}
	return c.UDPConn.WriteTo(b, dst)
}

// A generic system tunnel can be used only for the paired computer's validated
// manual endpoint. It has the same OS routing as the source probe.
type manualSystemSocket struct {
	transport.UDPConn
	tunnel *manualSystemTunnel
	local  netip.Addr
}

func (c manualSystemSocket) WriteTo(b []byte, dst net.Addr) (int, error) {
	if u, ok := dst.(*net.UDPAddr); ok && c.tunnel.allows(c.local, u.AddrPort()) {
		return c.UDPConn.WriteTo(b, dst)
	}
	return 0, errNonMeshDestination
}

func (r *routeNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	var local netip.Addr
	if addr != nil {
		local = addr.AddrPort().Addr().Unmap()
	}
	if r.owned[local] {
		c, err := r.embedded.listenUDP(network, addr)
		if err != nil {
			return nil, err
		}
		return meshSocket{c}, nil
	}
	c, e := r.Net.ListenUDP(network, addr)
	if e == nil {
		if r.overlay[local] {
			return meshSocket{c}, nil
		}
		if r.systemTunnel.enabled.Load() && r.systemTunnel.sources[local] {
			return manualSystemSocket{UDPConn: c, tunnel: &r.systemTunnel, local: local}, nil
		}
	}
	return c, e
}

// Classify only from interfaces we discovered locally. A remote address in
// carrier space cannot turn an ordinary connection into a Tailscale path.
func (r *routeNet) PreferredICE(local, remote string) bool {
	if (len(r.overlay) == 0 && !r.systemTunnel.matched.Load()) || (r.preference != "native" && r.preference != "tailscale") {
		return false
	}
	ip, err := netip.ParseAddr(local)
	if err != nil {
		return false
	}
	if r.preference == "native" {
		ip = ip.Unmap()
		return !r.overlay[ip] && !r.systemTunnel.sources[ip]
	}
	dst, err := netip.ParseAddr(remote)
	return err == nil && r.meshPair(ip, dst)
}
