package peer

import (
	"net"
	"net/netip"
	"sync"

	"github.com/pion/ice/v4"
)

const (
	directPortAttribute = "a=x-sharkode-direct-port:1\r\n"
	directHostPort      = 52918
)

type directHostSocket struct {
	mux   *ice.UDPMuxDefault
	users int
}

// The current and incoming sessions may overlap during a handover. Share the
// listening socket, and give each ICE generation its own Pion mux connection.
type directHostLease struct {
	sockets      map[netip.Addr]*directHostSocket
	onlyLoopback bool
}

var directHostPorts = struct {
	sync.Mutex
	sockets map[netip.Addr]*directHostSocket
}{sockets: make(map[netip.Addr]*directHostSocket)}

func (r *routeNet) AdditionalHostUDP(ufrag string, ip netip.Addr) net.PacketConn {
	if r.directHost == nil || r.directHost.onlyLoopback || !usableDirectIP(ip) || r.overlay[ip] || overlayAddress(ip) {
		return nil
	}
	return r.directHostConn(ufrag, ip)
}

// A userspace VPN may deliver a peer's UDP packets to localhost. Keep this
// socket private to inbound ICE checks and share the normal offer's lease.
func (r *routeNet) directLoopbackUDP(ufrag string) net.PacketConn {
	host, ok := r.Net.(interface{ supportsLoopbackDelivery() bool })
	if r.directHost == nil || !ok || !host.supportsLoopbackDelivery() {
		return nil
	}
	return r.directHostConn(ufrag, netip.AddrFrom4([4]byte{127, 0, 0, 1}))
}

type directLoopbackConn struct{ net.PacketConn }

func localProxyAddr(addr net.Addr) bool {
	udp, ok := addr.(*net.UDPAddr)
	return ok && udp.IP.To4() != nil && udp.IP.IsLoopback()
}

func (c directLoopbackConn) ReadFrom(b []byte) (int, net.Addr, error) {
	for {
		n, addr, err := c.PacketConn.ReadFrom(b)
		if err != nil || localProxyAddr(addr) {
			return n, addr, err
		}
	}
}

func (c directLoopbackConn) WriteTo(b []byte, dst net.Addr) (int, error) {
	if !localProxyAddr(dst) {
		return 0, net.InvalidAddrError("non-loopback UDP destination")
	}
	return c.PacketConn.WriteTo(b, dst)
}

func (r *routeNet) directHostConn(ufrag string, ip netip.Addr) net.PacketConn {
	directHostPorts.Lock()
	defer directHostPorts.Unlock()
	if r.directHost.sockets == nil {
		return nil
	}
	bound := r.directHost.sockets[ip]
	if bound == nil {
		bound = directHostPorts.sockets[ip]
		if bound == nil || bound.mux.IsClosed() {
			family := "udp4"
			if ip.Is6() {
				family = "udp6"
			}
			addr := net.UDPAddrFromAddrPort(netip.AddrPortFrom(ip, directHostPort))
			conn, err := r.Net.ListenUDP(family, addr)
			if err != nil {
				return nil // Keep the usual ephemeral candidates if the port is occupied.
			}
			params := ice.UDPMuxParams{UDPConn: conn}
			if ip.IsLoopback() {
				params.UDPConn = directLoopbackConn{conn}
				params.PassiveHandover = true
			}
			bound = &directHostSocket{mux: ice.NewUDPMuxDefault(params)}
			directHostPorts.sockets[ip] = bound
		}
		r.directHost.sockets[ip] = bound
		bound.users++
	}
	conn, _ := bound.mux.GetConn(ufrag, bound.mux.LocalAddr())
	return conn
}

func (r *routeNet) releaseDirectHost() {
	if r.directHost == nil {
		return
	}
	directHostPorts.Lock()
	defer directHostPorts.Unlock()
	for ip, bound := range r.directHost.sockets {
		bound.users--
		if bound.users == 0 {
			if directHostPorts.sockets[ip] == bound {
				delete(directHostPorts.sockets, ip)
			}
			_ = bound.mux.Close()
		}
	}
	r.directHost.sockets = nil
}
