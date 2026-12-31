package peer

import (
	"github.com/pion/stun/v4"
	w "github.com/pion/webrtc/v4"
	"strings"
	"testing"
)

func TestInitialSTUNPolicy(t *testing.T) {
	for _, endpoint := range []string{"stun:gateway.example.invalid:443", "stun:192.0.2.45:443", "stun:custom.example:443", ""} {
		for _, full := range []bool{false, true} {
			link, err := NewViewerLink(endpoint, "", "auto", full)
			if err != nil {
				t.Fatal(err)
			}
			want := (endpoint == "stun:gateway.example.invalid:443" || endpoint == "stun:192.0.2.45:443")
			for _, server := range discoveryServers("stun:gateway.example.invalid:443", true) {
				parsed, e := stun.ParseURI(server.URLs[0])
				if e != nil {
					t.Fatal(e)
				}
				uri := parsed.String()
				if link.network.ShortSTUNRetry(uri) != (want && (uri == endpoint || uri == "stun:"+primaryIPv6)) {
					t.Errorf("endpoint=%s full=%t unexpected policy for %s", endpoint, full, uri)
				}
			}
			if link.network.ShortSTUNRetry(endpoint) != want || link.network.PaceInitialChecks() != builtInPrimary(endpoint) {
				t.Errorf("endpoint=%s full=%t unexpected primary policy", endpoint, full)
			}
			link.Close()
		}
	}
}

func TestRetryDiscovery(t *testing.T) {
	for _, endpoint := range []string{"stun:gateway.example.invalid:443", "stun:192.0.2.45:443"} {
		normal, full := discoveryServers(endpoint, false), discoveryServers(endpoint, true)
		if len(normal) != 3 || normal[2].URLs[0] != full[2].URLs[0] || len(full) != 4 || full[2].URLs[0] != "stun:[2408:4005:310:e400:79c8:f852:4988:f9c5]:443" || full[3].URLs[0] != "stun:stun.cloudflare.com:3478" {
			t.Fatal("server policy")
		}
	}
	if len(discoveryServers("", true)) != 0 || len(discoveryServers("stun:custom.example:443", true)) != 1 {
		t.Fatal("custom servers changed")
	}
	for addr, expected := range map[string]bool{"2001:db8::1": true, "192.0.2.1": true, "fe80::1": false, "10.0.1.1": false, "::": false, "": false} {
		if usableMapping(&w.ICECandidate{Typ: w.ICECandidateTypeSrflx, Address: addr}) != expected {
			t.Fatal(addr)
		}
	}
}
func TestRetryCompatibility(t *testing.T) {
	for _, mode := range []string{"initial", "retry", "legacyHost", "legacyViewer"} {
		t.Run(mode, func(t *testing.T) {
			a, err := NewViewerLink("", "", "auto", mode == "retry" || mode == "legacyHost")
			if err != nil {
				t.Fatal(err)
			}
			defer a.Close()
			if err = a.EnableVideoReceiver(); err != nil {
				t.Fatal(err)
			}
			o, err := a.Offer()
			if err != nil {
				t.Fatal(err)
			}
			if mode == "legacyViewer" {
				o = strings.ReplaceAll(o, routingAttribute, "")
			}
			if strings.Contains(o, retryAttribute) != (mode == "retry" || mode == "legacyHost") {
				t.Fatal("bad offer hint")
			}
			var b *Link
			if mode == "legacyHost" {
				b, err = NewLink("", "")
			} else {
				b, err = NewAnswerLink("", o)
			}
			if err != nil {
				t.Fatal(err)
			}
			defer b.Close()
			if b.thorough != (mode == "retry") {
				t.Fatal("wrong gather mode")
			}
			ans, err := b.Answer(o)
			if err != nil {
				t.Fatal(err)
			}
			if mode == "legacyHost" {
				ans = strings.ReplaceAll(ans, routingAttribute, "")
			}
			if err = a.Accept(ans); err != nil || !a.Ready(5000) || !b.Ready(5000) {
				t.Fatalf("handshake %v", err)
			}
			if a.planner.enabled.Load() != (mode == "initial" || mode == "retry") {
				t.Fatal("unexpected negotiated path policy")
			}
			if err = a.Send([]byte("ping")); err != nil {
				t.Fatal(err)
			}
			if data, err := b.Read(1000); err != nil || string(data) != "ping" {
				t.Fatal("no data")
			}
		})
	}
}

func TestPublicMappingEvidence(t *testing.T) {
	for addr, want := range map[string]bool{"10.0.0.1": false, "100.64.0.5": false, "100.127.255.255": false, "198.19.255.254": false, "198.51.100.2": true} {
		c := &w.ICECandidate{Typ: w.ICECandidateTypeSrflx, Address: addr}
		summary := summarize("a=candidate:1 1 udp 1 " + addr + " 45000 typ srflx")
		if !summary.v4 || summary.mapped4 != want || usableMapping(c) != want {
			t.Fatal(addr, summary)
		}
	}
}

func TestFirstMobileDiscovery(t *testing.T) {
	for _, tc := range []struct {
		scope, preference string
		servers           int
	}{
		{"pdp_ip0", "auto", 4}, {"=rmnet_data0", "auto", 4}, {"", "auto", 3}, {"en", "auto", 3}, {"=rmnet_data0", "tailscale", 3},
	} {
		p, err := NewViewerLink("stun:"+primaryDNS, tc.scope, tc.preference, false)
		if err != nil {
			t.Fatal(err)
		}
		defer p.Close()
		if got := len(p.pc.GetConfiguration().ICEServers); got != tc.servers || p.thorough || p.network.tcp != nil {
			t.Fatal(tc, got)
		}
	}
}
