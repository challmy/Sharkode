package peer

import (
	"encoding/json"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

// Both interfaces can reach the endpoint, but the system initially chooses en0.
type multiRoutePhone struct{ transport.Net }

func (multiRoutePhone) supportsSystemDirect() bool { return true }

func (multiRoutePhone) Interfaces() ([]*transport.Interface, error) {
	return []*transport.Interface{labInterface("en0", "100.80.0.1"), labInterface("pdp_ip0", "100.80.0.3")}, nil
}

func (n multiRoutePhone) DialUDP(network string, src, dst *net.UDPAddr) (transport.UDPConn, error) {
	return n.Net.DialUDP(network, &net.UDPAddr{IP: net.IPv4(100, 80, 0, 1)}, dst)
}

func TestManualSourceFallback(t *testing.T) {
	for _, mode := range []string{"working", "no-response"} {
		t.Run(mode, func(t *testing.T) {
			router, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "100.80.0.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
			if err != nil {
				t.Fatal(err)
			}
			makeNet := func(ips ...string) *vnet.Net {
				n, err := vnet.NewNet(&vnet.NetConfig{StaticIPs: ips})
				if err != nil {
					t.Fatal(err)
				}
				if err = router.AddNet(n); err != nil {
					t.Fatal(err)
				}
				return n
			}
			a, b := makeNet("100.80.0.1", "100.80.0.3"), makeNet("100.80.0.2")
			var primary, alternative atomic.Int32
			router.AddChunkFilter(func(c vnet.Chunk) bool {
				switch c.SourceAddr().(*net.UDPAddr).IP.String() {
				case "100.80.0.1":
					primary.Add(1)
					return mode == "working"
				case "100.80.0.3":
					alternative.Add(1)
				}
				return true
			})
			if err = router.Start(); err != nil {
				t.Fatal(err)
			}
			defer router.Stop()
			v, err := linkOnNetwork("", "", "auto", false, multiRoutePhone{a})
			if err != nil {
				t.Fatal(err)
			}
			defer v.Close()
			if err = v.SetDirectTarget("100.80.0.2", 52918); err != nil {
				t.Fatal(err)
			}
			offer, err := v.Offer()
			if err != nil {
				t.Fatal(err)
			}
			h, err := linkOnNetwork("", "", "auto", false, testFixedPort{b})
			if err != nil {
				t.Fatal(err)
			}
			defer h.Close()
			answer, err := h.Answer(manualOnly(offer))
			if err != nil {
				t.Fatal(err)
			}
			if err = v.Accept(manualOnly(answer)); err != nil {
				t.Fatal(err)
			}
			if !v.Ready(2500) || !h.Ready(1000) || primary.Load() == 0 || (alternative.Load() > 0) != (mode == "no-response") {
				t.Fatalf("system checks=%d, fallback packets=%d, progress=%s", primary.Load(), alternative.Load(), v.ConnectionProgress())
			}
			if err = v.Send([]byte("ping")); err != nil {
				t.Fatal(err)
			}
			if data, e := h.Read(1000); e != nil || string(data) != "ping" {
				t.Fatal("manual path lost data", e)
			}
		})
	}
}

// A system tunnel gains Mesh classification when the Tailnet IPv6 is present.
type dualStackPhone struct{ *routedPhoneNet }

func (n dualStackPhone) Interfaces() ([]*transport.Interface, error) {
	return []*transport.Interface{labInterface("pdp_ip0", "192.0.2.8"), labInterface("utun5", "100.64.0.4", "fd7a:115c:a1e0::4")}, nil
}

func (n dualStackPhone) DialUDP(network string, src, dst *net.UDPAddr) (transport.UDPConn, error) {
	c, e := n.routedPhoneNet.DialUDP(network, src, dst)
	if e != nil {
		return nil, e
	}
	return systemTunnelConn{c}, nil
}

type systemTunnelConn struct{ transport.UDPConn }

func (c systemTunnelConn) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4(100, 64, 0, 4), Port: c.UDPConn.LocalAddr().(*net.UDPAddr).Port}
}

// A cold VPN may take longer to return its first packet than a normal
// interface. The phone still has an explicit tunnel for this destination.
type coldVPNPhone struct{ *routedPhoneNet }

func (n coldVPNPhone) Interfaces() ([]*transport.Interface, error) {
	return []*transport.Interface{labInterface("pdp_ip0", "192.0.2.8"), labInterface("utun0", "198.18.0.1")}, nil
}

func (n coldVPNPhone) DialUDP(network string, src, dst *net.UDPAddr) (transport.UDPConn, error) {
	conn, err := n.routedPhoneNet.DialUDP(network, src, dst)
	if err != nil {
		return nil, err
	}
	return &coldVPNConn{UDPConn: conn}, nil
}

type coldVPNConn struct {
	transport.UDPConn
	started bool
}

func (c *coldVPNConn) ReadFrom(b []byte) (int, net.Addr, error) {
	if !c.started {
		c.started = true
		time.Sleep(850 * time.Millisecond)
	}
	return c.UDPConn.ReadFrom(b)
}

func TestManualVPNWithRemoteCandidates(t *testing.T) {
	for _, mode := range []string{"dual-stack", "advertised", "trickle", "cold-vpn"} {
		t.Run(mode, func(t *testing.T) {
			base, err := vnet.NewNet(&vnet.NetConfig{})
			if err != nil {
				t.Fatal(err)
			}
			for _, addr := range []string{"192.0.2.8", "100.64.0.4"} {
				if err = base.AddAddress("eth0", &net.IPNet{IP: net.ParseIP(addr).To4(), Mask: net.CIDRMask(24, 32)}); err != nil {
					t.Fatal(err)
				}
			}
			phone := &routedPhoneNet{Net: base}
			var adapter transport.Net = phone
			scope := ""
			if mode == "dual-stack" {
				adapter = dualStackPhone{phone}
			} else if mode == "cold-vpn" {
				adapter = coldVPNPhone{phone}
				scope = "pdp_ip"
			}
			v, err := linkOnNetwork("", scope, "auto", false, adapter)
			if err != nil {
				t.Fatal(err)
			}
			defer v.Close()
			if err = v.SetDirectTarget("100.64.0.9", 0); err != nil {
				t.Fatal(err)
			}
			if mode == "trickle" {
				v.EnableTrickle()
			}
			offer, err := v.Offer()
			if err != nil {
				t.Fatal(err)
			}
			offer = manualOnly(offer)
			h, err := answerLinkOnNetwork("", offer, loopbackHostNet{base})
			if err != nil {
				t.Fatal(err)
			}
			defer h.Close()
			answer, err := h.Answer(offer)
			if err != nil {
				t.Fatal(err)
			}
			answer = manualOnly(answer)
			const exact = "1 1 udp 2122260223 100.64.0.9 52918 typ host"
			switch mode {
			case "advertised", "cold-vpn":
				answer = strings.Replace(answer, "a=ice-ufrag:", "a=candidate:"+exact+"\r\na=ice-ufrag:", 1)
			case "trickle":
				answer = strings.ReplaceAll(answer, directLoopbackAttribute, "")
			}
			if err = v.Accept(answer); err != nil {
				t.Fatal(err)
			}
			if mode == "trickle" {
				batch := candidateUpdate{Generation: iceGeneration(h.pc.LocalDescription()), Lines: []string{exact}, DirectLoopback: true, Complete: true}
				data, err := json.Marshal(batch)
				if err != nil {
					t.Fatal(err)
				}
				if err = v.ApplyBatch(string(data)); err != nil {
					t.Fatal(err)
				}
			}
			if !v.Ready(1800) || !h.Ready(800) || !strings.Contains(v.ConnectionProgress(), `"manual":true`) || phone.leaks.Load() != 0 {
				t.Fatalf("unexpected probes=%d, progress=%s", phone.leaks.Load(), v.ConnectionProgress())
			}
		})
	}
}

func TestManualMeshSources(t *testing.T) {
	src := netip.MustParseAddr("100.64.0.4")
	dst := netip.MustParseAddrPort("100.64.0.9:52918")
	r := &routeNet{Net: &routedPhoneNet{}, overlay: map[netip.Addr]bool{src: true}, owned: map[netip.Addr]bool{src: true}}
	r.recordDirectEndpoint(dst)
	if r.directEndpointAllowed(src.String(), dst.Addr().String(), 52918) {
		t.Fatal("embedded source treated as system route")
	}
	delete(r.owned, src)
	if !r.directEndpointAllowed(src.String(), dst.Addr().String(), 52918) {
		t.Fatal("real system tunnel was rejected")
	}
	for _, ip := range []string{"198.18.0.1", "203.0.113.5", "10.0.0.12"} {
		r.recordDirectEndpoint(netip.AddrPortFrom(netip.MustParseAddr(ip), 52918))
		if r.directEndpointAllowed(src.String(), ip, 52918) {
			t.Fatal("mesh source allowed to contact a non-Tailnet target")
		}
	}
}
