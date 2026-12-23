package peer

import (
	"net"
	"strings"
	"testing"

	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

// A userspace VPN can deliver to localhost even when the host has no
// interface eligible for publication in SDP.
type loopbackOnlyHostNet struct{ loopbackHostNet }

func (loopbackOnlyHostNet) Interfaces() ([]*transport.Interface, error) {
	return []*transport.Interface{labInterface("utun0", "198.18.0.1")}, nil
}

func TestLoopbackOnlyAnswerWithoutTrickle(t *testing.T) {
	for _, mode := range []string{"automatic", "fixed", "ordinary", "occupied"} {
		t.Run(mode, func(t *testing.T) {
			base, err := vnet.NewNet(&vnet.NetConfig{})
			if err != nil {
				t.Fatal(err)
			}
			if err := base.AddAddress("eth0", &net.IPNet{IP: net.IPv4(192, 0, 2, 9), Mask: net.CIDRMask(24, 32)}); err != nil {
				t.Fatal(err)
			}
			viewer, err := linkOnNetwork("", "", "auto", false, &routedPhoneNet{Net: base})
			if err != nil {
				t.Fatal(err)
			}
			defer viewer.Close()
			if mode != "ordinary" {
				port := 0
				if mode == "fixed" {
					port = directHostPort
				}
				if err := viewer.SetDirectTarget("100.64.0.9", port); err != nil {
					t.Fatal(err)
				}
			}
			if mode == "occupied" {
				busy, err := base.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: directHostPort})
				if err != nil {
					t.Fatal(err)
				}
				defer busy.Close()
			}
			offer, err := viewer.Offer()
			if err != nil {
				t.Fatal(err)
			}
			host, err := answerLinkOnNetwork("", offer, loopbackOnlyHostNet{loopbackHostNet{base}})
			if err != nil {
				t.Fatal(err)
			}
			defer host.Close()
			answer, err := host.Answer(offer)
			if mode == "ordinary" || mode == "occupied" {
				if err == nil || err.Error() != "no ICE candidates" || answer != "" {
					t.Fatal("expected failure without a usable listener", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(answer, directLoopbackAttribute) || strings.Contains(answer, "a=candidate:") {
				t.Fatal("expected only the loopback confirmation, without published candidates")
			}
			if err := viewer.Accept(answer); err != nil || !viewer.Ready(1800) || !host.Ready(1000) {
				t.Fatal("loopback-only ICE failed", err, viewer.ConnectionProgress())
			}
			if err := viewer.Send([]byte("ping")); err != nil {
				t.Fatal(err)
			}
			if data, err := host.Read(1000); err != nil || string(data) != "ping" {
				t.Fatal("missing request on loopback", err)
			}
			if err := host.Send([]byte("pong")); err != nil {
				t.Fatal(err)
			}
			if data, err := viewer.Read(1000); err != nil || string(data) != "pong" {
				t.Fatal("missing response from loopback", err)
			}
		})
	}
}
