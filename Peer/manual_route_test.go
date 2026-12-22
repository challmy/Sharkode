package peer

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
	w "github.com/pion/webrtc/v4"
)

type manualRouteNet struct {
	transport.Net
	ifaces      []*transport.Interface
	source      netip.Addr
	probes      []netip.AddrPort
	writes      []netip.AddrPort
	routeFailed bool
}

func (n *manualRouteNet) Interfaces() ([]*transport.Interface, error) {
	return n.ifaces, nil
}

func (n *manualRouteNet) DialUDP(_ string, _ *net.UDPAddr, remote *net.UDPAddr) (transport.UDPConn, error) {
	n.probes = append(n.probes, remote.AddrPort())
	if n.routeFailed {
		return nil, errors.New("no route")
	}
	return &manualRouteSocket{n: n, local: net.UDPAddrFromAddrPort(netip.AddrPortFrom(n.source, 1024))}, nil
}

func (n *manualRouteNet) ListenUDP(_ string, local *net.UDPAddr) (transport.UDPConn, error) {
	return &manualRouteSocket{n: n, local: local}, nil
}

type manualRouteSocket struct {
	transport.UDPConn
	n     *manualRouteNet
	local *net.UDPAddr
}

func (s *manualRouteSocket) LocalAddr() net.Addr { return s.local }
func (s *manualRouteSocket) Close() error        { return nil }

func (s *manualRouteSocket) WriteTo(p []byte, remote net.Addr) (int, error) {
	s.n.writes = append(s.n.writes, remote.(*net.UDPAddr).AddrPort())
	return len(p), nil
}

func TestManualSystemTunnelRouting(t *testing.T) {
	sources := []struct {
		lan, tunnel, remote, public, network string
	}{
		{"192.168.0.121", "198.18.0.1", "100.87.0.8:4242", "93.184.215.5", "udp4"},
		{"2001:db8:1::10", "fd00::1234", "[fd7a:115c:a1e0::123]:4242", "2606:2800:220:1::1", "udp6"},
	}
	for _, tc := range sources {
		t.Run(tc.network, func(t *testing.T) {
			base := &manualRouteNet{
				ifaces: []*transport.Interface{labInterface("en0", tc.lan), labInterface("utun3", tc.tunnel)},
				source: netip.MustParseAddr(tc.tunnel),
			}
			r, err := networkForLink(base, "", newPathPlanner())
			if err != nil {
				t.Fatal(err)
			}
			r.preference = "tailscale"
			end := netip.MustParseAddrPort(tc.remote)
			dst := end.Addr().String()
			if ifaces, _ := r.Interfaces(); len(ifaces) != 1 || r.allowManualMeshTarget(end) || len(base.probes) != 0 {
				t.Fatal("gathering or checking a private tunnel before local opt-in")
			}
			r.enableManualSystemTunnel()
			if ifaces, _ := r.Interfaces(); len(ifaces) != 2 || ifaces[1].Name != "utun3" {
				t.Fatal("manual route omitted the system tunnel", ifaces)
			}
			port := int(end.Port())
			if r.PreferredICE(tc.tunnel, dst) || r.AllowICEPair(tc.tunnel, dst, port, "sharktail") {
				t.Fatal("unverified tunnel candidate was eligible")
			}
			if !r.allowManualMeshTarget(end) || !r.allowManualMeshTarget(end) || len(base.probes) != 1 || len(base.writes) != 0 {
				t.Fatal("route discovery failed, repeated a probe, or sent a packet", base.probes, base.writes)
			}
			if !r.AllowICEPair(tc.tunnel, dst, port, "sharktail") || !r.AllowICEPair(tc.tunnel, dst, port, "sdp") ||
				!r.PreferredICE(tc.tunnel, dst) || r.AllowICEPair(tc.lan, dst, port, "sharktail") || r.PreferredICE(tc.lan, dst) {
				t.Fatal("verified system route was mixed with ordinary LAN")
			}
			if r.AllowICEPair(tc.tunnel, dst, port+1, "sdp") || r.AllowICEPair(tc.tunnel, dst, port+65536, "sdp") {
				t.Fatal("bound interface admitted a non-configured UDP port")
			}
			if !r.AllowICEPair(tc.lan, tc.public, port, "sharkpublic") || r.AllowICEPair(tc.tunnel, tc.public, port, "sharkpublic") ||
				r.PreferredICE(tc.tunnel, tc.public) {
				t.Fatal("public endpoint must use an ordinary socket")
			}
			if got := r.pathKind(w.ICECandidateStats{IP: tc.tunnel}, w.ICECandidateStats{IP: dst}); got != "mesh" {
				t.Fatalf("verified system tunnel path reported as %q", got)
			}
			if got := r.pathKind(w.ICECandidateStats{IP: tc.tunnel}, w.ICECandidateStats{IP: tc.public}); got == "mesh" {
				t.Fatal("public path classified as Mesh")
			}
			conn, err := r.ListenUDP(tc.network, net.UDPAddrFromAddrPort(netip.AddrPortFrom(base.source, 0)))
			if err != nil {
				t.Fatal(err)
			}
			wrongPort := netip.AddrPortFrom(end.Addr(), end.Port()+1)
			publicEnd := netip.AddrPortFrom(netip.MustParseAddr(tc.public), end.Port())
			for _, target := range []netip.AddrPort{wrongPort, publicEnd} {
				if _, err := conn.WriteTo([]byte("test"), net.UDPAddrFromAddrPort(target)); !errors.Is(err, errNonMeshDestination) {
					t.Fatal("system mesh socket accepted unverified endpoint", target, err)
				}
			}
			if _, err := conn.WriteTo([]byte("test"), net.UDPAddrFromAddrPort(end)); err != nil || len(base.writes) != 1 || base.writes[0] != end {
				t.Fatal("system mesh packet never reached the OS UDP socket", err, base.writes)
			}
		})
	}
}

func TestManualSystemTunnelRejectsNonTunnelRoute(t *testing.T) {
	for _, failed := range []bool{false, true} {
		base := &manualRouteNet{
			ifaces:      []*transport.Interface{labInterface("pdp_ip0", "100.87.0.5"), labInterface("utun3", "198.18.0.1")},
			source:      netip.MustParseAddr("100.87.0.5"),
			routeFailed: failed,
		}
		r, err := networkForLink(base, "", newPathPlanner())
		if err != nil {
			t.Fatal(err)
		}
		r.preference = "tailscale"
		r.enableManualSystemTunnel()
		end := netip.MustParseAddrPort("100.87.0.8:4242")
		if r.allowManualMeshTarget(end) || r.PreferredICE(base.source.String(), end.Addr().String()) {
			t.Fatal("carrier route or failed route became a mesh", failed)
		}
		if !r.AllowICEPair(base.source.String(), "93.184.215.5", 4242, "sdp") {
			t.Fatal("ordinary fallback was disabled")
		}
	}
}

type systemTunnelLabNet struct{ manualRouteNet }

func (n *systemTunnelLabNet) ListenUDP(network string, local *net.UDPAddr) (transport.UDPConn, error) {
	// Model the local UDP socket on the VPN's synthetic address. On the
	// Tailnet side Surge presents the phone's actual overlay address.
	if local == nil || local.AddrPort().Addr().Unmap() != n.source {
		return n.Net.ListenUDP(network, local)
	}
	mapped := *local
	mapped.IP = net.ParseIP("100.80.0.1")
	conn, err := n.Net.ListenUDP(network, &mapped)
	if err != nil {
		return nil, err
	}
	return systemTunnelLabUDP{UDPConn: conn, ip: local.IP}, nil
}

type systemTunnelLabUDP struct {
	transport.UDPConn
	ip net.IP
}

func (c systemTunnelLabUDP) LocalAddr() net.Addr {
	addr := *c.UDPConn.LocalAddr().(*net.UDPAddr)
	addr.IP = c.ip
	return &addr
}

func TestManualSystemTunnelICE(t *testing.T) {
	for _, mode := range []string{"hidden-tailnet-IP", "advertised-tailnet-IP"} {
		t.Run(mode, func(t *testing.T) {
			testManualSystemTunnelICE(t, mode == "hidden-tailnet-IP")
		})
	}
}

func testManualSystemTunnelICE(t *testing.T, hideTailnetIP bool) {
	t.Helper()
	router, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "100.80.0.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
	if err != nil {
		t.Fatal(err)
	}
	makeNet := func(ip string) *vnet.Net {
		n, err := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{ip}})
		if err != nil {
			t.Fatal(err)
		}
		if err = router.AddNet(n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	viewerNet, hostNet := makeNet("100.80.0.1"), makeNet("100.80.0.2")
	if err := router.Start(); err != nil {
		t.Fatal(err)
	}
	defer router.Stop()
	tunnelIP := netip.MustParseAddr("198.18.0.1")
	systemNet := &systemTunnelLabNet{manualRouteNet{
		Net:    viewerNet,
		ifaces: []*transport.Interface{labInterface("utun3", tunnelIP.String())},
		source: tunnelIP,
	}}
	viewer, err := linkOnNetwork("", "", "tailscale", false, systemNet)
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.Close()
	host, err := linkOnNetwork("", "", "auto", false, pathLab{Net: hostNet, ifs: []*transport.Interface{labInterface("tailscale0", "100.80.0.2")}, delays: new([2]atomic.Int64)})
	if err != nil {
		t.Fatal(err)
	}
	defer host.Close()
	if viewer.network.embedded != nil || len(viewer.network.overlay) != 0 {
		t.Fatal("test accidentally used embedded or preidentified overlay")
	}
	viewer.manual.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("100.80.0.2")}, nil
	}
	if err := viewer.SetTailnetTarget("desktop.example.ts.net", 0); err != nil {
		t.Fatal(err)
	}
	offer, err := viewer.Offer()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(offer, tunnelIP.String()) {
		t.Fatal("no synthetic UDP candidate was gathered")
	}
	answer, err := host.Answer(strings.ReplaceAll(offer, tunnelIP.String(), "192.168.1.1"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(answer, "100.80.0.2") {
		t.Fatal("no host UDP candidate was gathered")
	}
	if hideTailnetIP {
		answer = strings.ReplaceAll(answer, "100.80.0.2", "192.168.1.2")
	}
	if err := viewer.Accept(answer); err != nil {
		t.Fatal(err)
	}
	if !viewer.Ready(4500) || !host.Ready(4500) || selected(viewer) != tunnelIP.String() {
		t.Fatal("no working ICE pair on the system VPN", viewer.ConnectionProgress())
	}
	if !strings.Contains(viewer.ConnectionProgress(), `"mesh":{"phase":4`) {
		t.Fatal("active route should be verified and selected by ICE", viewer.ConnectionProgress())
	}
	if err := viewer.Send([]byte("manual over system VPN")); err != nil {
		t.Fatal(err)
	}
	if payload, err := host.Read(1500); err != nil || string(payload) != "manual over system VPN" {
		t.Fatalf("system VPN did not carry data: %q (%v)", payload, err)
	}
}
