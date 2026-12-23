package peer

import (
	"net"
	"net/netip"
	"testing"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

func TestDirectHostPortLease(t *testing.T) {
	ip := netip.MustParseAddr("192.0.2.8")
	router, err := vnet.NewRouter(&vnet.RouterConfig{
		CIDR: "192.0.2.0/24", LoggerFactory: logging.NewDefaultLoggerFactory(),
	})
	if err != nil {
		t.Fatal(err)
	}
	base, err := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{ip.String()}})
	if err != nil {
		t.Fatal(err)
	}
	if err = router.AddNet(base); err != nil {
		t.Fatal(err)
	}
	if err = router.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = router.Stop() })

	addr := net.UDPAddrFromAddrPort(netip.AddrPortFrom(ip, directHostPort))
	listener, err := base.ListenUDP("udp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	newLease := func() *routeNet {
		r := &routeNet{Net: base, directHost: &directHostLease{sockets: make(map[netip.Addr]*directHostSocket)}}
		t.Cleanup(r.releaseDirectHost)
		return r
	}
	first, second := newLease(), newLease()
	if c := first.AdditionalHostUDP("occupied", ip); c != nil {
		_ = c.Close()
		t.Fatal("occupied port should leave the ordinary ICE candidates available")
	}
	_ = listener.Close()

	oldConn := first.AdditionalHostUDP("previous", ip)
	if oldConn == nil {
		t.Fatal("fixed port unavailable after it was released")
	}
	newConn := second.AdditionalHostUDP("incoming", ip)
	if newConn == nil {
		_ = oldConn.Close()
		t.Fatal("incoming offer could not reuse the existing socket")
	}
	_ = oldConn.Close()
	first.releaseDirectHost()
	later := newLease()
	laterConn := later.AdditionalHostUDP("next", ip)
	if laterConn == nil || laterConn.LocalAddr().String() != addr.String() {
		_ = newConn.Close()
		t.Fatal("closing the previous offer released the shared listener too early")
	}
	_ = laterConn.Close()
	_ = newConn.Close()
	second.releaseDirectHost()
	later.releaseDirectHost()
	listener, err = base.ListenUDP("udp4", addr)
	if err != nil {
		t.Fatal("listener survived the last offer:", err)
	}
	_ = listener.Close()
}

type loopbackHostNet struct{ transport.Net }

func (loopbackHostNet) supportsLoopbackDelivery() bool { return true }

func TestDirectHostLoopbackScope(t *testing.T) {
	base, err := vnet.NewNet(&vnet.NetConfig{})
	if err != nil {
		t.Fatal(err)
	}
	host := &routeNet{Net: loopbackHostNet{base}}
	if host.directLoopbackUDP("ordinary") != nil {
		t.Fatal("ordinary offer acquired a loopback listener")
	}
	lease := func() *directHostLease { return &directHostLease{sockets: make(map[netip.Addr]*directHostSocket)} }
	host.directHost = lease()
	defer host.releaseDirectHost()
	unsupported := &routeNet{Net: base, directHost: lease()}
	defer unsupported.releaseDirectHost()
	if unsupported.directLoopbackUDP("unsupported") != nil {
		t.Fatal("unsupported network acquired a loopback listener")
	}
	addr := &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 52918}
	occupied, err := base.ListenUDP("udp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	if host.directLoopbackUDP("busy") != nil {
		t.Fatal("acquired an occupied port")
	}
	_ = occupied.Close()
	conn := host.directLoopbackUDP("first")
	if conn == nil || conn.LocalAddr().String() != addr.String() {
		t.Fatal("missing loopback-only listener")
	}
	defer conn.Close()
	if host.AllowICEEndpoint("127.0.0.1", "192.0.2.5", 4000, "1") ||
		host.AllowICEEndpoint("192.0.2.9", "127.0.0.1", 4000, "1") {
		t.Fatal("a signaled address must not trigger loopback probes")
	}
	offLoopback := &net.UDPAddr{IP: net.IPv4(192, 0, 2, 1), Port: 52918}
	_, err = conn.WriteTo([]byte("probe"), offLoopback)
	if _, ok := err.(net.InvalidAddrError); !ok {
		t.Fatal("loopback socket did not reject a non-loopback destination", err)
	}
	next := &routeNet{Net: loopbackHostNet{base}, directHost: lease()}
	defer next.releaseDirectHost()
	second := next.directLoopbackUDP("second")
	if second == nil {
		t.Fatal("handover could not reuse listener")
	}
	_ = conn.Close()
	host.releaseDirectHost()
	if leaked, err := base.ListenUDP("udp4", addr); err == nil {
		_ = leaked.Close()
		t.Fatal("handover released listener prematurely")
	}
	_ = second.Close()
	next.releaseDirectHost()
	if next.directLoopbackUDP("late") != nil {
		t.Fatal("late ICE gathering reopened a closed listener")
	}
	free, err := base.ListenUDP("udp4", addr)
	if err != nil {
		t.Fatal("listener survived last offer", err)
	}
	_ = free.Close()
}
