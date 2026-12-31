package peer

import (
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/pion/stun/v4"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

// A VPN can reuse its local UDP source port while the Mac still has the
// previous ICE session open during a handover.
type handoffPhoneNet struct {
	*routedPhoneNet
	source *net.UDPAddr
	opened chan transport.UDPConn
}

func (n *handoffPhoneNet) DialUDP(network string, src, dst *net.UDPAddr) (transport.UDPConn, error) {
	conn, err := n.Net.DialUDP(network, n.source, &net.UDPAddr{IP: n.source.IP, Port: directHostPort})
	if err != nil {
		return nil, err
	}
	n.opened <- conn
	return routedPhoneConn{conn, dst}, nil
}

func TestDirectHostLoopbackHandoff(t *testing.T) {
	base, err := vnet.NewNet(&vnet.NetConfig{})
	if err != nil {
		t.Fatal(err)
	}
	if err = base.AddAddress("eth0", &net.IPNet{IP: net.IPv4(192, 0, 2, 9), Mask: net.CIDRMask(24, 32)}); err != nil {
		t.Fatal(err)
	}
	phone := &handoffPhoneNet{
		routedPhoneNet: &routedPhoneNet{Net: base},
		source:         &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 44777},
		opened:         make(chan transport.UDPConn, 1),
	}
	connect := func() (*Link, *Link) {
		t.Helper()
		viewer, err := linkOnNetwork("", "", "auto", false, phone)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(viewer.Close)
		if err = viewer.SetDirectTarget("100.64.0.9", directHostPort); err != nil {
			t.Fatal(err)
		}
		offer, err := viewer.Offer()
		if err != nil {
			t.Fatal(err)
		}
		offer = manualOnly(offer)
		host, err := answerLinkOnNetwork("", offer, loopbackHostNet{base})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(host.Close)
		answer, err := host.Answer(offer)
		if err != nil {
			t.Fatal(err)
		}
		if err = viewer.Accept(manualOnly(answer)); err != nil || !viewer.Ready(2000) || !host.Ready(1000) {
			t.Fatal("loopback ICE handover failed", err, viewer.ConnectionProgress())
		}
		return viewer, host
	}
	_, previous := connect()
	// Lose the UDP path without sending a graceful close to the Mac.
	if err = (<-phone.opened).Close(); err != nil {
		t.Fatal(err)
	}
	viewer, host := connect()
	previous.Close()
	if err = viewer.Send([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	if data, err := host.Read(1000); err != nil || string(data) != "ping" {
		t.Fatal("replacement lost the source after retiring the old session", err)
	}
	if err = host.Send([]byte("pong")); err != nil {
		t.Fatal(err)
	}
	if data, err := viewer.Read(1000); err != nil || string(data) != "pong" {
		t.Fatal("replacement did not receive the response", err)
	}
	host.Close()
	listener, err := base.ListenUDP("udp4", &net.UDPAddr{IP: phone.source.IP, Port: directHostPort})
	if err != nil {
		t.Fatal("last session did not release the listener", err)
	}
	_ = listener.Close()
}

func TestDirectHostLoopbackMapping(t *testing.T) {
	base, err := vnet.NewNet(&vnet.NetConfig{})
	if err != nil {
		t.Fatal(err)
	}
	host := &routeNet{Net: loopbackHostNet{base}, directHost: &directHostLease{sockets: make(map[netip.Addr]*directHostSocket)}}
	defer host.releaseDirectHost()
	old := host.directLoopbackUDP("old")
	next := host.directLoopbackUDP("next")
	if old == nil || next == nil {
		t.Fatal("missing shared loopback listener")
	}
	defer old.Close()
	defer next.Close()
	proxy, err := base.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	send := func(from net.PacketConn, to net.PacketConn, b []byte) {
		t.Helper()
		if _, err := from.WriteTo(b, to.LocalAddr()); err != nil {
			t.Fatal(err)
		}
	}
	receive := func(conn net.PacketConn, want []byte) {
		t.Helper()
		if err := conn.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
			t.Fatal(err)
		}
		var buf [256]byte
		n, _, err := conn.ReadFrom(buf[:])
		if err != nil || string(buf[:n]) != string(want) {
			t.Fatal("wrong ICE session received data", err)
		}
	}
	// Only an agent's successful response may change data ownership.
	success := stun.MustBuild(stun.TransactionID, stun.BindingSuccess).Raw
	request := stun.MustBuild(stun.TransactionID, stun.BindingRequest, stun.NewUsername("next:viewer")).Raw
	send(old, proxy, success)
	send(proxy, next, request)
	receive(next, request)
	send(proxy, old, []byte("before"))
	receive(old, []byte("before"))

	send(next, proxy, success)
	send(old, proxy, stun.MustBuild(stun.TransactionID, stun.BindingRequest).Raw)
	send(proxy, next, []byte("after"))
	receive(next, []byte("after"))
}
