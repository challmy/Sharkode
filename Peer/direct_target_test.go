package peer

import (
	"context"
	"encoding/json"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

func TestDirectTargetValidation(t *testing.T) {
	for _, address := range []string{"192.168.1.8", "203.0.113.8", "2001:db8::8", "fd12:3456::8", "Mac.Example.com", "mac.example.com.", "mac.local"} {
		if !ValidDirectTarget(address, 0) || !ValidDirectTarget(address, 52918) {
			t.Errorf("rejected address %q", address)
		}
	}
	for _, address := range []string{"", "mac", "https://mac.example.com", "mac.example.com:4321", "mac.example.com/path", "mac.example.com\n", "m..example.com", "256.0.0.1", "127.0.0.1", "::1", "fe80::1%en0", "224.0.0.1", "::ffff:127.0.0.1", "100.100.100.100"} {
		if ValidDirectTarget(address, 0) {
			t.Errorf("accepted invalid address %q", address)
		}
	}
	for _, port := range []int{-1, 65536} {
		if ValidDirectTarget("mac.example.com", port) {
			t.Errorf("accepted invalid port %d", port)
		}
	}
}

func TestDirectTargetAutoPorts(t *testing.T) {
	var direct directTarget
	direct.addresses = []netip.Addr{
		netip.MustParseAddr("10.20.0.3"),
		netip.MustParseAddr("203.0.113.8"),
		netip.MustParseAddr("2001:db8::8"),
		netip.MustParseAddr("198.18.1.2"),
	}
	network := &routeNet{preference: "auto"}
	got := direct.candidates(network, []string{
		"1 1 udp 99 10.20.0.7 4000 typ host",
		"2 1 udp 99 203.0.113.7 4001 typ srflx raddr 10.20.0.7 rport 4000",
		"3 1 udp 99 203.0.113.8 5000 typ srflx raddr 10.20.0.7 rport 4000",
		"4 1 udp 99 2001:db8::8 5001 typ host",
		"5 1 tcp 99 2001:db8::8 5002 typ host tcptype passive",
	})
	if len(got) != 1 || !strings.Contains(got[0], "10.20.0.3 4000 typ host") {
		t.Fatalf("automatic candidates: %v", got)
	}
	for _, dest := range []string{"10.20.0.3:4000", "203.0.113.8:5000", "[2001:db8::8]:5001"} {
		ap := netip.MustParseAddrPort(dest)
		if !network.PreferredICEEndpoint(directTestLocal(ap.Addr()), ap.Addr().String(), int(ap.Port())) {
			t.Errorf("expected preferred paired endpoint %s", dest)
		}
	}
	for _, dest := range []string{"203.0.113.8:4000", "203.0.113.8:4001", "[2001:db8::8]:5002", "198.18.1.2:4000"} {
		ap := netip.MustParseAddrPort(dest)
		if network.PreferredICEEndpoint(directTestLocal(ap.Addr()), ap.Addr().String(), int(ap.Port())) {
			t.Errorf("accepted unconfirmed automatic port %s", dest)
		}
	}
	network.overlay = map[netip.Addr]bool{netip.MustParseAddr("100.64.0.1"): true}
	if network.AllowICEEndpoint("100.64.0.1", "203.0.113.8", 5000, directFoundation) ||
		network.AllowICEEndpoint("10.20.0.1", "203.0.113.8", 5001, directFoundation) ||
		!network.AllowICEEndpoint("10.20.0.1", "203.0.113.8", 5000, directFoundation) {
		t.Fatal("manual address sent an unregistered port or used an embedded socket")
	}
	network.preference = "tailscale"
	if network.PreferredICEEndpoint("10.20.0.1", "203.0.113.8", 5000) ||
		!network.PreferredICEEndpoint("100.64.0.1", "100.64.0.2", 5000) {
		t.Fatal("manual address displaced explicit Tailscale preference")
	}
}

func directTestLocal(remote netip.Addr) string {
	if remote.Is6() {
		return "2001:db8::1"
	}
	return "10.20.0.1"
}

func TestDirectTargetWithoutTailscale(t *testing.T) {
	for _, mode := range []string{"lan-auto", "public-explicit", "public-retry", "unreachable-fallback"} {
		t.Run(mode, func(t *testing.T) {
			subnet, viewerIP, hostIP := "10.20.0.0/24", "10.20.0.1", "10.20.0.2"
			if strings.HasPrefix(mode, "public-") {
				subnet, viewerIP, hostIP = "203.0.113.0/24", "203.0.113.1", "203.0.113.2"
			}
			router, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: subnet, LoggerFactory: logging.NewDefaultLoggerFactory()})
			if err != nil {
				t.Fatal(err)
			}
			makeNet := func(ip string) *vnet.Net {
				n, e := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{ip}})
				if e != nil {
					t.Fatal(e)
				}
				if e = router.AddNet(n); e != nil {
					t.Fatal(e)
				}
				return n
			}
			// Keep the offer and answer on ordinary interfaces. Port 0 in
			// LAN mode borrows the authenticated matching-family host port.
			delays := new([2]atomic.Int64)
			viewer, err := linkOnNetwork("", "", "auto", false, pathLab{Net: makeNet(viewerIP), ifs: []*transport.Interface{labInterface("en0", viewerIP)}, delays: delays})
			if err != nil {
				t.Fatal(err)
			}
			defer viewer.Close()
			hostNet := pathLab{Net: makeNet(hostIP), ifs: []*transport.Interface{labInterface("en0", hostIP)}, delays: delays}
			if err = router.Start(); err != nil {
				t.Fatal(err)
			}
			defer router.Stop()
			port := 0
			target := hostIP
			switch mode {
			case "public-explicit", "public-retry":
				port = 52918
			case "unreachable-fallback":
				target = "10.20.0.9"
				port = 52918
			}
			viewer.direct.lookup = func(ctx context.Context, family, name string) ([]netip.Addr, error) {
				if family != "ip" || name != "mac.example.com." {
					t.Errorf("non-system DNS arguments %q %q", family, name)
				}
				if _, ok := ctx.Deadline(); !ok {
					t.Error("lookup has no deadline")
				}
				return []netip.Addr{netip.MustParseAddr(target)}, nil
			}
			if err = viewer.SetDirectTarget("Mac.Example.com", port); err != nil {
				t.Fatal(err)
			}
			offer, err := viewer.Offer()
			if err != nil {
				t.Fatal(err)
			}
			if mode != "unreachable-fallback" {
				offer = strings.ReplaceAll(offer, viewerIP, "10.20.0.98")
			}
			host, err := answerLinkOnNetwork("", offer, hostNet)
			if err != nil {
				t.Fatal(err)
			}
			defer host.Close()
			answer, err := host.Answer(offer)
			if err != nil {
				t.Fatal(err)
			}
			if mode != "unreachable-fallback" {
				answer = strings.ReplaceAll(answer, hostIP, "10.20.0.99")
			}
			if mode == "lan-auto" || mode == "public-retry" {
				if err = viewer.Accept("invalid SDP\r\n" + answer); err == nil {
					t.Fatal("accepted invalid SDP")
				}
				if len(viewer.direct.added) != 0 || viewer.network.hasDirect.Load() {
					t.Fatal("rejected answer left manual candidates registered")
				}
			}
			started := time.Now()
			if err = viewer.Accept(answer); err != nil || !viewer.Ready(4500) || !host.Ready(4500) {
				t.Fatal("manual/fallback handshake failed", err, viewer.ConnectionProgress())
			}
			if elapsed := time.Since(started); mode == "unreachable-fallback" && elapsed > time.Second {
				t.Fatalf("manual candidate delayed fallback: %v", elapsed)
			}
			pair, err := viewer.pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
			if err != nil || pair == nil || pair.Remote.Address != hostIP {
				t.Fatalf("unexpected selected path: %v, %v", pair, err)
			}
			if strings.HasPrefix(mode, "public-") && int(pair.Remote.Port) != port {
				t.Fatalf("connection did not use configured UDP port: %d", pair.Remote.Port)
			}
			var progress map[string]struct {
				Phase  int
				Manual bool
			}
			raw := viewer.ConnectionProgress()
			if err = json.Unmarshal([]byte(raw), &progress); err != nil {
				t.Fatal(err)
			}
			selected := false
			for _, row := range progress {
				if row.Phase == 4 {
					selected = true
					if row.Manual != (mode != "unreachable-fallback") {
						t.Fatalf("unexpected manual status for selected path: %s", raw)
					}
				}
			}
			if !selected {
				t.Fatalf("connection progress omitted selected path: %s", raw)
			}
			if err = viewer.Send([]byte("address direct")); err != nil {
				t.Fatal(err)
			}
			if got, err := host.Read(1500); err != nil || string(got) != "address direct" {
				t.Fatalf("wrong received payload %q, %v", got, err)
			}
		})
	}
}

func TestDirectTargetAutoComparesDirectEndpoints(t *testing.T) {
	for _, tc := range []struct {
		name        string
		fastManual  bool
		port        int
		updateDelay time.Duration
	}{
		{name: "fast-fixed", port: 52918, fastManual: true},
		{name: "slow-fixed", port: 52918},
		{name: "slow-trickle-auto", updateDelay: 260 * time.Millisecond},
	} {
		t.Run(tc.name, func(t *testing.T) {
			testDirectTargetPreferredPath(t, tc.port, tc.updateDelay, tc.fastManual)
		})
	}
}

func testDirectTargetPreferredPath(t *testing.T, port int, updateDelay time.Duration, fastManual bool) {
	t.Helper()
	router, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "203.0.113.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
	if err != nil {
		t.Fatal(err)
	}
	var delays [2]atomic.Int64
	delays[0].Store(2)
	delays[1].Store(150)
	expected := "203.0.113.2"
	if fastManual {
		delays[0].Store(150)
		delays[1].Store(2)
		expected = "203.0.113.102"
	}
	link := func(first, second string, fixed bool) *Link {
		t.Helper()
		n, e := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{first, second}})
		if e != nil {
			t.Fatal(e)
		}
		if e = router.AddNet(n); e != nil {
			t.Fatal(e)
		}
		var base transport.Net = n
		if fixed {
			base = testFixedPort{n}
		}
		p, e := linkOnNetwork("", "", "auto", false, pathLab{Net: base, ifs: []*transport.Interface{labInterface("en0", first, second)}, delays: &delays})
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(p.Close)
		return p
	}
	viewer := link("203.0.113.1", "203.0.113.101", false)
	host := link("203.0.113.2", "203.0.113.102", true)
	if err = router.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = router.Stop() })

	viewer.direct.lookup = func(ctx context.Context, _, _ string) ([]netip.Addr, error) {
		select {
		case <-time.After(150 * time.Millisecond):
			return []netip.Addr{netip.MustParseAddr("203.0.113.102")}, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	if err = viewer.SetDirectTarget("mac.example.com", port); err != nil {
		t.Fatal(err)
	}
	if updateDelay > 0 {
		viewer.EnableTrickle()
	}
	offer, err := viewer.Offer()
	if err != nil {
		t.Fatal(err)
	}
	answer, err := host.Answer(strings.ReplaceAll(offer, "203.0.113.101", "203.0.113.103"))
	if err != nil {
		t.Fatal(err)
	}
	// The faster path is normally nominated before the other lane can
	// finish and the legacy peer cannot switch after the first nomination.
	answer = strings.ReplaceAll(strings.ReplaceAll(answer, "203.0.113.102", "203.0.113.104"), routingAttribute, "")
	if err = viewer.Accept(answer); err != nil {
		t.Fatal(err)
	}
	if updateDelay > 0 {
		time.Sleep(updateDelay)
		if err = viewer.ApplyBatch(host.CandidateBatch()); err != nil {
			t.Fatal("late candidate exchange failed", err)
		}
	}
	if !viewer.Ready(4500) || !host.Ready(4500) {
		t.Fatal("ICE failed", err, viewer.ConnectionProgress())
	}
	pair, err := viewer.pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
	if err != nil || pair == nil || pair.Remote.Address != expected {
		t.Fatalf("wanted faster route %s, got %v (%v)", expected, pair, err)
	}
}

func TestDirectAddressCheck(t *testing.T) {
	for input, want := range map[string]string{"::1": "invalid", "192.168.1.88": "IPv4", "2001:db8::5": "IPv6", "https://example.org": "invalid"} {
		if got := CheckDirectTarget(input, 52918); got != want {
			t.Errorf("%s: %s", input, got)
		}
	}
}
