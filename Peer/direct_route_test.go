package peer

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

// Model a phone with no route from its explicitly bound cellular address.
// Only UDP sockets opened without a source address reach the configured peer.
type routedPhoneNet struct {
	transport.Net
	attempts atomic.Int32
	leaks    atomic.Int32
}

func (*routedPhoneNet) supportsSystemDirect() bool { return true }

func (n *routedPhoneNet) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, e := n.Net.ListenUDP(network, addr)
	if e != nil {
		return nil, e
	}
	return blockedCellularConn{c, &n.leaks}, nil
}

type blockedCellularConn struct {
	transport.UDPConn
	leaks *atomic.Int32
}

func (c blockedCellularConn) WriteTo(b []byte, dst net.Addr) (int, error) {
	if dst.String() == "100.64.0.9:52918" {
		c.leaks.Add(1)
	}
	return 0, net.ErrClosed
}

func (n *routedPhoneNet) DialUDP(network string, src, dst *net.UDPAddr) (transport.UDPConn, error) {
	n.attempts.Add(1)
	if src != nil || network != "udp4" || dst.String() != "100.64.0.9:52918" {
		return nil, net.ErrClosed
	}
	c, e := n.Net.DialUDP(network, nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 52918})
	if e != nil {
		return nil, e
	}
	return routedPhoneConn{c, dst}, nil
}

type routedPhoneConn struct {
	transport.UDPConn
	target *net.UDPAddr
}

func (c routedPhoneConn) LocalAddr() net.Addr {
	return &net.UDPAddr{IP: net.IPv4(198, 18, 0, 1), Port: c.UDPConn.LocalAddr().(*net.UDPAddr).Port}
}

func (c routedPhoneConn) RemoteAddr() net.Addr { return c.target }

func (c routedPhoneConn) ReadFrom(b []byte) (int, net.Addr, error) {
	n, _, e := c.UDPConn.ReadFrom(b)
	return n, c.target, e
}

func manualOnly(sdp string) string {
	var keep []string
	for _, line := range strings.Split(sdp, "\r\n") {
		if !strings.HasPrefix(line, "a=candidate:") {
			keep = append(keep, line)
		}
	}
	return strings.Join(keep, "\r\n")
}

func TestSystemDirectICE(t *testing.T) {
	for _, mode := range []string{"manual", "automatic", "late-confirmation", "same-mesh-target", "unavailable"} {
		t.Run(mode, func(t *testing.T) {
			base, e := vnet.NewNet(&vnet.NetConfig{})
			if e != nil {
				t.Fatal(e)
			}
			if e = base.AddAddress("eth0", &net.IPNet{IP: net.IPv4(192, 0, 2, 9), Mask: net.CIDRMask(24, 32)}); e != nil {
				t.Fatal(e)
			}
			phone := &routedPhoneNet{Net: base}
			v, e := linkOnNetwork("", "", "auto", false, phone)
			if e != nil {
				t.Fatal(e)
			}
			defer v.Close()
			v.direct.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
				return []netip.Addr{netip.MustParseAddr("100.64.0.9")}, nil
			}
			port := 0
			if mode == "manual" {
				port = 52918
			}
			if mode == "same-mesh-target" {
				// The embedded route is configured but can't reach this peer.
				v.network.overlay[netip.MustParseAddr("100.64.0.8")] = true
				if e = v.SetTailnetTarget("100.64.0.9", 52918); e != nil {
					t.Fatal(e)
				}
			}
			if e = v.SetDirectTarget("computer.example.com", port); e != nil {
				t.Fatal(e)
			}
			if mode == "late-confirmation" {
				v.EnableTrickle()
			}
			offer, e := v.Offer()
			if e != nil {
				t.Fatal(e)
			}
			if !strings.Contains(offer, directPortAttribute) && !strings.Contains(offer, directLoopbackAttribute) {
				t.Fatal("no request for a fixed host listener")
			}
			var hostNet transport.Net = loopbackHostNet{base}
			if mode == "unavailable" {
				hostNet = base
			}
			offer = manualOnly(offer)
			host, e := answerLinkOnNetwork("", offer, hostNet)
			if e != nil {
				t.Fatal(e)
			}
			defer host.Close()
			answer, e := host.Answer(offer)
			if e != nil {
				t.Fatal(e)
			}
			if strings.Contains(answer, "127.0.0.1") ||
				strings.Contains(answer, "192.0.2.9 52918 typ host") != (port != 0) {
				t.Fatal("unexpected advertised host listener")
			}
			if mode == "late-confirmation" {
				answer = strings.ReplaceAll(answer, directLoopbackAttribute, "")
			}
			if e = v.Accept(manualOnly(answer)); e != nil {
				t.Fatal(e)
			}
			if mode == "late-confirmation" {
				if v.network.hasDirect.Load() {
					t.Fatal("unconfirmed port was used before trickle update")
				}
				var batch candidateUpdate
				if err := json.Unmarshal([]byte(host.CandidateBatch()), &batch); err != nil || !batch.DirectLoopback {
					t.Fatal("missing late confirmation", err)
				}
				batch.Lines = nil
				raw, err := json.Marshal(batch)
				if err != nil {
					t.Fatal(err)
				}
				if err := v.ApplyBatch(string(raw)); err != nil {
					t.Fatal(err)
				}
			}
			if mode == "unavailable" {
				if v.network.hasDirect.Load() || phone.attempts.Load() != 0 {
					t.Fatal("assumed an unconfirmed automatic port")
				}
				return
			}
			if !v.Ready(1800) || !host.Ready(1000) || !strings.Contains(v.ConnectionProgress(), `"manual":true`) {
				t.Fatal("system-routed ICE was not selected", v.ConnectionProgress(), phone.attempts.Load())
			}
			if phone.attempts.Load() != 1 || phone.leaks.Load() != 0 {
				t.Fatal("unexpected route count", phone.attempts.Load(), phone.leaks.Load())
			}
			if strings.Contains(v.pc.LocalDescription().SDP, "198.18.0.1") {
				t.Fatal("system source leaked into signaling")
			}
			if e = v.Send([]byte("check")); e != nil {
				t.Fatal(e)
			}
			if b, e := host.Read(1000); e != nil || string(b) != "check" {
				t.Fatal("missing data", e)
			}
		})
	}
}

func TestLoopbackPortEligibility(t *testing.T) {
	network := &routeNet{Net: &routedPhoneNet{}}
	network.peerLoopbackReady.Store(true)
	for _, tc := range []struct {
		address  string
		eligible bool
	}{
		{"100.64.0.9", true}, {"fd7a:115c:a1e0::9", true},
		{"198.18.1.1", true}, {"fd00:6152::9", true},
		{"203.0.113.9", false}, {"2001:db8::9", false}, {"192.168.0.1", false},
	} {
		t.Run(tc.address, func(t *testing.T) {
			ip := netip.MustParseAddr(tc.address)
			target := directTarget{address: tc.address, addresses: []netip.Addr{ip}}
			if (target.listenerRequest(network) == directLoopbackAttribute) != tc.eligible {
				t.Fatal("unexpected request for loopback delivery")
			}
			got := target.candidates(network, nil)
			if tc.eligible && (len(got) != 1 || !strings.Contains(got[0], " 52918 typ host")) {
				t.Fatal("missing confirmed endpoint")
			}
			if !tc.eligible && len(got) != 0 {
				t.Fatal("inferred a port for an unrelated target")
			}
		})
	}
}

func TestSystemDirectScope(t *testing.T) {
	target := netip.MustParseAddrPort("[fd7a:115c:a1e0::9]:52918")
	conn := systemDirectConn{target: target}
	other := netip.AddrPortFrom(target.Addr(), 5000)
	if !conn.AllowRemoteUDP(target, directFoundation) || conn.AllowRemoteUDP(other, directFoundation) ||
		conn.AllowRemoteUDP(target, "sharktail") {
		t.Fatal("system socket paired outside its endpoint")
	}
	if n, err := conn.WriteTo(nil, net.UDPAddrFromAddrPort(other)); err == nil || n != 0 {
		t.Fatal("unexpected packet to an unrelated port")
	}
}

func TestSystemRouteFailureKeepsNativeCandidates(t *testing.T) {
	phone := &routedPhoneNet{}
	network := &routeNet{Net: phone}
	network.GatherLocalOnlyUDP("test", func(net.PacketConn) bool {
		t.Fatal("registered a failed socket")
		return false
	})
	end := netip.MustParseAddrPort("100.64.0.9:52123")
	network.recordDirectEndpoint(end)
	network.recordDirectEndpoint(end)
	if phone.attempts.Load() != 1 || !network.AllowICEEndpoint("192.0.2.9", "100.64.0.9", 52123, directFoundation) {
		t.Fatal("a failed routed socket disabled the ordinary candidate")
	}
	for _, addr := range []string{"192.168.0.3:5000", "203.0.113.8:5000"} {
		network.recordDirectEndpoint(netip.MustParseAddrPort(addr))
	}
	if phone.attempts.Load() != 1 {
		t.Fatal("replaced ordinary LAN or public paths with VPN sockets")
	}
}

func TestSystemRouteSocketBudget(t *testing.T) {
	phone := &routedPhoneNet{}
	network := &routeNet{Net: phone}
	network.GatherLocalOnlyUDP("test", func(net.PacketConn) bool { return false })
	ip := netip.MustParseAddr("100.64.0.9")
	target := directTarget{addresses: []netip.Addr{ip}}
	for port := 5000; port < 5010; port++ {
		target.candidates(network, []string{fmt.Sprintf("1 1 udp 99 %s %d typ host", ip, port)})
	}
	if phone.attempts.Load() > directPortsPerIP {
		t.Fatal("unbounded system sockets for advertised ports", phone.attempts.Load())
	}
	if !network.directEndpointAllowed("192.0.2.9", ip.String(), 5009) {
		t.Fatal("existing negotiated endpoint lost when system socket budget was reached")
	}
}
