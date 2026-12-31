package peer

import (
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/pion/logging"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

func TestTailnetTargetValidation(t *testing.T) {
	for _, ip := range []string{"", "0.0.0.0", "192.168.1.2", "100.63.0.1", "100.100.100.100", "fd7a:115c:a1e0::53", "::ffff:100.66.2.3", "fd7a:115c:a1e0::3%en0", "example.com", "100.66.1.2\r\nx"} {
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
	if r.AllowICEPair("10.0.0.1", "sharktail") || !r.AllowICEPair("100.80.0.1", "sharktail") {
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

// The viewer sees no system tunnel. The host advertises a private address
// with its real UDP port, simulating an address hidden by a userspace VPN.
func TestEmbeddedManualICE(t *testing.T) {
	for _, mode := range []string{"discovered-port", "fixed-port", "bad-hint-fallback"} {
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
	if mode != "bad-hint-fallback" {
		answer = strings.ReplaceAll(answer, "100.80.0.2", "192.168.1.2")
	}
	if mode == "fixed-port" {
		answer = strings.ReplaceAll(answer, " 52918 ", " 4321 ")
	}
	if err = viewer.Accept(answer); err != nil {
		t.Fatal(err)
	}
	if !viewer.Ready(4500) || !host.Ready(4500) || selected(viewer) != "100.80.0.1" || len(viewer.manual.sent) == 0 {
		t.Fatal("manual route failed", viewer.ConnectionProgress())
	}
	if err = viewer.Send([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	data, err := host.Read(1500)
	if err != nil || string(data) != "hello" {
		t.Fatal("missing message", err)
	}
}
