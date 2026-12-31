//go:build shark_tailnet && !ios

package peer

import (
	"context"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/pion/transport/v5/vnet"

	"tailscale.com/net/netns"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

// Exercise tsnet itself with two local, disposable nodes and no user login.
// go test -tags shark_tailnet -run TestLocalTailnetICE .
func TestLocalTailnetICE(t *testing.T) {
	netns.SetEnabled(false)
	defer netns.SetEnabled(true)
	control := &testcontrol.Server{DERPMap: integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"), Logf: logger.Discard}
	control.HTTPTestServer = httptest.NewUnstartedServer(control)
	control.HTTPTestServer.Start()
	defer control.HTTPTestServer.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	endpoint := func(name string) (*Link, netip.Addr) {
		s := &tsnet.Server{Dir: t.TempDir(), Hostname: name, ControlURL: control.HTTPTestServer.URL, Logf: logger.Discard, UserLogf: logger.Discard}
		t.Cleanup(func() { s.Close() })
		if _, err := s.Up(ctx); err != nil {
			t.Fatal(err)
		}
		ip, _ := s.TailscaleIPs()
		if !overlayAddress(ip) {
			t.Fatal("test node missing IPv4")
		}
		setOverlay(&embeddedNode{ips: []netip.Addr{ip}, server: s})
		defer setOverlay(nil)
		base, e := vnet.NewNet(&vnet.NetConfig{})
		if e != nil {
			t.Fatal(e)
		}
		p, err := linkOnNetwork("", "", "tailscale", false, pathLab{Net: base})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(p.Close)
		return p, ip
	}
	a, local := endpoint("viewer")
	b, remote := endpoint("host")
	if err := a.SetTailnetTarget(remote.String(), 0); err != nil {
		t.Fatal(err)
	}
	offer, err := a.Offer()
	if err != nil {
		t.Fatal(err)
	}
	// Neither peer can initiate via the advertised address. Only the
	// manually added candidate can start the exchange.
	answer, err := b.Answer(strings.ReplaceAll(offer, local.String(), "192.168.10.8"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(answer, remote.String()) {
		t.Fatal("no embedded address")
	}
	if err = a.Accept(strings.ReplaceAll(answer, remote.String(), "192.168.10.7")); err != nil {
		t.Fatal(err)
	}
	if !a.Ready(8000) || !b.Ready(8000) || selected(a) != local.String() {
		t.Fatal("handshake failed", a.ConnectionProgress())
	}
	for _, pair := range [][2]*Link{{a, b}, {b, a}} {
		if err := pair[0].Send([]byte("test payload")); err != nil {
			t.Fatal(err)
		}
		got, err := pair[1].Read(2000)
		if err != nil || string(got) != "test payload" {
			t.Fatal("bad payload", err)
		}
	}
}
