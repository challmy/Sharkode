package peer

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

func TestTailnetTargetValidation(t *testing.T) {
	for _, ip := range []string{"", "0.0.0.0", "192.168.1.2", "100.63.0.1", "100.100.100.100", "fd7a:115c:a1e0::53", "::ffff:100.66.2.3", "fd7a:115c:a1e0::3%en0", "100.66.1.2\r\nx"} {
		if ValidTailnetTarget(ip, 443) {
			t.Fatal(ip)
		}
	}
	for _, ip := range []string{"100.87.1.2", "fd7a:115c:a1e0::123"} {
		if !ValidTailnetTarget(ip, 0) || !ValidTailnetTarget(ip, 65535) || ValidTailnetTarget(ip, -1) || ValidTailnetTarget(ip, 65536) {
			t.Fatal(ip)
		}
	}
	l := new(Link)
	if err := l.SetTailnetTarget("100.80.0.2", 5000); err != nil {
		t.Fatal(err)
	}
	r := &routeNet{}
	if len(l.manual.candidates(r, nil)) != 0 {
		t.Fatal("no overlay")
	}
	r.overlay = map[netip.Addr]bool{netip.MustParseAddr("100.80.0.1"): true}
	if r.AllowICEPair("10.0.0.1", "100.80.0.2", 5000, "sharktail") || !r.AllowICEPair("100.80.0.1", "100.80.0.2", 5000, "sharktail") {
		t.Fatal("source filtering")
	}
	if c := l.manual.candidates(r, nil); len(c) != 1 || !strings.Contains(c[0], "100.80.0.2 5000 typ host") {
		t.Fatal(c)
	}
	if len(l.manual.candidates(r, nil)) != 0 {
		t.Fatal("duplicate")
	}
	if err := l.SetTailnetTarget("100.80.0.2", 0); err != nil {
		t.Fatal(err)
	}
	if c := l.manual.candidates(r, []string{"3 1 udp 99 10.1.1.1 4321 typ host", "4 1 udp 99 8.8.8.8 3999 typ srflx", "3 1 tcp 99 10.1.1.1 5999 typ host tcptype passive"}); len(c) != 1 || !strings.Contains(c[0], "100.80.0.2 4321 typ host") {
		t.Fatal(c)
	}
}

func TestTailnetTargetDomainValidation(t *testing.T) {
	for _, name := range []string{"mac-surge.example.ts.net", "desktop.example.com", "home.example.net.", "xn--bcher-kva.example"} {
		if !ValidTailnetTarget(name, 0) || !ValidTailnetTarget(name, 40123) {
			t.Errorf("rejected domain %q", name)
		}
	}
	for _, name := range []string{"single", "http://host.example", "host.example/path", "host.example:443", "me@host.example", "a..example", "-a.example", "a-.example", "a_b.example", "host.example\r\nx", "x.example;ls", "host.example\\x", "100.121.154.02", "0x7f.0.0.1", strings.Repeat("a", 64) + ".example"} {
		if ValidTailnetTarget(name, 1) {
			t.Errorf("accepted invalid input %q", name)
		}
	}
}

func TestTailnetTargetResolution(t *testing.T) {
	v4 := netip.MustParseAddr("100.81.0.2")
	v6 := netip.MustParseAddr("fd7a:115c:a1e0::2")
	old := netip.MustParseAddr("93.184.215.5")
	newIP := netip.MustParseAddr("93.184.215.6")
	public6 := netip.MustParseAddr("2606:2800:220:1::1")
	var lookups int
	lookup := func(ctx context.Context, family, name string) ([]netip.Addr, error) {
		lookups++
		if family != "ip" || !strings.HasSuffix(name, ".") {
			t.Fatalf("expected absolute dual-stack DNS, got %s %s", family, name)
		}
		if deadline, ok := ctx.Deadline(); !ok || time.Until(deadline) > 2*time.Second {
			t.Fatal("no bounded DNS wait")
		}
		switch name {
		case "desktop.example.ts.net.":
			return []netip.Addr{old, v4, netip.MustParseAddr("::ffff:100.81.0.2"), v6, v6}, nil
		case "desktop.example.net.":
			if lookups < 3 {
				return []netip.Addr{old, public6}, nil
			}
			return []netip.Addr{newIP, public6}, nil
		case "restricted.example.ts.net.":
			return []netip.Addr{old, netip.MustParseAddr("100.100.100.100"), netip.MustParseAddr("fd7a:115c:a1e0::53")}, nil
		case "empty.example.net.":
			return nil, nil
		case "failed.example.net.":
			return nil, errors.New("DNS failure")
		case "timeout.example.net.":
			<-ctx.Done()
			return nil, ctx.Err()
		case "many.example.net.":
			return []netip.Addr{old, newIP, netip.MustParseAddr("93.184.215.7"), v4, v6, public6, netip.MustParseAddr("2606:2800:220:1::2")}, nil
		default:
			t.Fatalf("unexpected name %s", name)
			return nil, nil
		}
	}
	for _, tc := range []struct {
		name  string
		port  int
		want  []netip.Addr
		issue string
	}{
		{"100.81.0.2", 0, []netip.Addr{v4}, ""},
		{"fd7a:115c:a1e0::2", 1111, []netip.Addr{v6}, ""},
		{"Desktop.Example.ts.net", 0, []netip.Addr{v4, v6}, ""},
		{"desktop.example.net", 1111, []netip.Addr{old, public6}, ""},
		{"desktop.example.net.", 1111, []netip.Addr{newIP, public6}, ""},
		{"desktop.example.net", 0, nil, "port-required"},
		{"restricted.example.ts.net", 1111, nil, "no-tailnet-address"},
		{"empty.example.net", 0, nil, "dns-failed"},
		{"failed.example.net", 0, nil, "dns-failed"},
		{"timeout.example.net", 0, nil, "dns-failed"},
		{"many.example.net", 1111, []netip.Addr{v4, v6, old, public6}, ""},
	} {
		got, issue := resolveTailnetTarget(t.Context(), tc.name, tc.port, lookup)
		if !slices.Equal(got, tc.want) || issue != tc.issue {
			t.Errorf("%s:%d: got %v %q, want %v %q", tc.name, tc.port, got, issue, tc.want, tc.issue)
		}
	}
}

func TestTailnetTargetDualStackCandidates(t *testing.T) {
	viewer := new(Link)
	err := viewer.SetTailnetTarget("desktop.example.ts.net", 0)
	if err != nil {
		t.Fatal(err)
	}
	r := &routeNet{
		preference: "tailscale",
		overlay: map[netip.Addr]bool{
			netip.MustParseAddr("100.80.0.1"):        true,
			netip.MustParseAddr("fd7a:115c:a1e0::1"): true,
		},
	}
	if c := viewer.manual.candidates(r, []string{
		"3 1 udp 99 10.1.1.1 4321 typ host",
		"4 1 udp 99 fd00::a 4322 typ host",
		"5 1 udp 99 fd00::b 1234 typ srflx",
	}); len(c) != 0 {
		t.Fatal(c)
	}
	viewer.manual.addresses = []netip.Addr{netip.MustParseAddr("100.80.0.2"), netip.MustParseAddr("fd7a:115c:a1e0::2")}
	got := viewer.manual.candidates(r, nil)
	if len(got) != 2 || !strings.HasPrefix(got[0], "sharktail ") || !strings.Contains(got[0], "100.80.0.2 4321 typ host") ||
		!strings.HasPrefix(got[1], "sharktail ") || !strings.Contains(got[1], "fd7a:115c:a1e0::2 4322 typ host") {
		t.Fatal(got)
	}
}

func TestTailnetTargetPublicCandidate(t *testing.T) {
	viewer := new(Link)
	err := viewer.SetTailnetTarget("desktop.example.net", 48190)
	if err != nil {
		t.Fatal(err)
	}
	viewer.manual.addresses = []netip.Addr{netip.MustParseAddr("93.184.215.5")}
	r := &routeNet{preference: "tailscale", overlay: map[netip.Addr]bool{netip.MustParseAddr("100.80.0.1"): true}}
	got := viewer.manual.candidates(r, []string{"3 1 udp 99 10.1.1.1 4321 typ host"})
	if len(got) != 1 || !strings.HasPrefix(got[0], "sharkpublic ") || !strings.Contains(got[0], "93.184.215.5 48190 typ host") ||
		r.PreferredICE("100.80.0.1", "93.184.215.5") {
		t.Fatal(got)
	}
}

func TestPublicDDNSReconnectionICE(t *testing.T) {
	router, err := vnet.NewRouter(&vnet.RouterConfig{
		CIDR: "93.184.215.0/24", LoggerFactory: logging.NewDefaultLoggerFactory(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if err = router.Start(); err != nil {
		t.Fatal(err)
	}
	defer router.Stop()

	makeLink := func(ip string, fixed bool) *Link {
		t.Helper()
		n, e := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{ip}})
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
		link, e := linkOnNetwork("", "", "tailscale", false, pathLab{Net: base,
			ifs: []*transport.Interface{labInterface("en0", ip)}, delays: new([2]atomic.Int64)})
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(link.Close)
		return link
	}

	var dnsCalls atomic.Int32
	dns := func(context.Context, string, string) ([]netip.Addr, error) {
		last := dnsCalls.Add(1)
		return []netip.Addr{netip.AddrFrom4([4]byte{93, 184, 215, byte(last + 4)})}, nil
	}
	for i, remote := range []string{"93.184.215.5", "93.184.215.6"} {
		local := netip.AddrFrom4([4]byte{93, 184, 215, byte(i + 20)}).String()
		viewer, host := makeLink(local, false), makeLink(remote, true)
		viewer.manual.lookup = dns
		if err := viewer.SetTailnetTarget("desktop.example.net", 52918); err != nil {
			t.Fatal(err)
		}
		offer, err := viewer.Offer()
		if err != nil {
			t.Fatal(err)
		}
		answer, err := host.Answer(strings.ReplaceAll(offer, local, "10.1.1.1"))
		if err != nil {
			t.Fatal(err)
		}
		if err = viewer.Accept(strings.ReplaceAll(answer, remote, "10.1.1.2")); err != nil {
			t.Fatal(err)
		}
		if !viewer.Ready(4500) || !host.Ready(4500) || selected(viewer) != local {
			t.Fatal("manual public path failed", viewer.ConnectionProgress())
		}
		if progress := viewer.ConnectionProgress(); !strings.Contains(progress, `"v4"`) || strings.Contains(progress, `"mesh"`) {
			t.Fatal("unexpected path classification", progress)
		}
		viewer.Close()
		host.Close()
	}
	if got := dnsCalls.Load(); got != 2 {
		t.Errorf("expected one fresh DNS lookup per link, got %d", got)
	}
}

// The viewer sees no system tunnel. The host advertises a private address
// with its real UDP port, simulating an address hidden by a userspace VPN.
func TestEmbeddedManualICE(t *testing.T) {
	for _, mode := range []string{"discovered-port", "fixed-port", "domain-discovered-port", "bad-hint-fallback", "dns-failure-fallback"} {
		t.Run(mode, func(t *testing.T) { testEmbeddedPair(t, mode) })
	}
}

type testFixedPort struct{ *vnet.Net }

func (n testFixedPort) ListenUDP(network string, a *net.UDPAddr) (transport.UDPConn, error) {
	fixed := *a
	fixed.Port = 52918
	return n.Net.ListenUDP(network, &fixed)
}

func testEmbeddedPair(t *testing.T, mode string) {
	router, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "100.80.0.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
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
	a, b := makeNet("100.80.0.1"), makeNet("100.80.0.2")
	if err = router.Start(); err != nil {
		t.Fatal(err)
	}
	defer router.Stop()
	host, err := linkOnNetwork("", "", "auto", false, pathLab{Net: testFixedPort{b}, ifs: []*transport.Interface{labInterface("tailscale0", "100.80.0.2")}, delays: new([2]atomic.Int64)})
	if err != nil {
		t.Fatal(err)
	}
	defer host.Close()
	setOverlay(&embeddedNode{ips: []netip.Addr{netip.MustParseAddr("100.80.0.1")}, server: a})
	defer setOverlay(nil)
	viewer, err := linkOnNetwork("", "", "tailscale", false, pathLab{Net: a})
	if err != nil {
		t.Fatal(err)
	}
	defer viewer.Close()
	target, port := "100.80.0.2", 0
	if mode == "fixed-port" {
		port = 52918
	}
	if mode == "bad-hint-fallback" {
		target = "100.80.0.77"
		port = 52791
	}
	if mode == "domain-discovered-port" || mode == "dns-failure-fallback" {
		target = "desktop.example.ts.net"
		viewer.manual.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
			if mode == "dns-failure-fallback" {
				return nil, &net.DNSError{IsNotFound: true}
			}
			return []netip.Addr{netip.MustParseAddr("100.80.0.2")}, nil
		}
	}
	if err = viewer.SetTailnetTarget(target, port); err != nil {
		t.Fatal(err)
	}
	offer, err := viewer.Offer()
	if err != nil {
		t.Fatal(err)
	}
	answer, err := host.Answer(strings.ReplaceAll(offer, "100.80.0.1", "192.168.1.1"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(answer, "100.80.0.2") {
		t.Fatal("missing host address")
	}
	if mode != "bad-hint-fallback" && mode != "dns-failure-fallback" {
		answer = strings.ReplaceAll(answer, "100.80.0.2", "192.168.1.2")
	}
	if mode == "fixed-port" {
		answer = strings.ReplaceAll(answer, " 52918 ", " 4321 ")
	}
	if err = viewer.Accept(answer); err != nil {
		t.Fatal(err)
	}
	if !viewer.Ready(4500) || !host.Ready(4500) || selected(viewer) != "100.80.0.1" {
		t.Fatal("manual route failed", viewer.ConnectionProgress())
	}
	viewer.manual.Lock()
	added := len(viewer.manual.sent)
	viewer.manual.Unlock()
	if (added > 0) == (mode == "dns-failure-fallback") {
		t.Fatalf("unexpected number of added candidates: %d", added)
	}
	if err = viewer.Send([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	data, err := host.Read(1500)
	if err != nil || string(data) != "hello" {
		t.Fatal("missing message", err)
	}
}
