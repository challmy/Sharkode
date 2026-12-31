package peer

import (
	"net"
	"net/netip"
	"testing"
	"testing/synctest"

	"github.com/pion/ice/v4"
	"github.com/pion/transport/v5/vnet"
)

// Trickle can deliver both hints while the phone is still gathering local
// sockets. Each hint authorizes its own path to one remote transport address.
func TestLateLocalCandidatesWithTwoHints(t *testing.T) {
	for _, first := range []string{"sharktail", directFoundation} {
		t.Run(first, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				testLateLocalCandidates(t, first)
			})
		})
	}
}

func testLateLocalCandidates(t *testing.T, first string) {
	base, err := vnet.NewNet(&vnet.NetConfig{})
	if err != nil {
		t.Fatal(err)
	}
	mesh := netip.MustParseAddr("100.64.0.8")
	end := netip.MustParseAddrPort("100.64.0.9:52918")
	network := &routeNet{Net: base, overlay: map[netip.Addr]bool{mesh: true}}
	network.recordDirectEndpoint(end)
	agent, err := ice.NewAgentWithOptions(ice.WithNet(network), ice.WithMulticastDNSMode(ice.MulticastDNSModeDisabled))
	if err != nil {
		t.Fatal(err)
	}
	defer agent.Close()
	newHint := func(foundation string) ice.Candidate {
		t.Helper()
		hint, err := ice.NewCandidateHost(&ice.CandidateHostConfig{
			Network: "udp", Component: 1, Address: end.Addr().String(), Port: int(end.Port()), Foundation: foundation,
		})
		if err != nil {
			t.Fatal(err)
		}
		return hint
	}
	addHint := func(hint ice.Candidate) {
		t.Helper()
		if err := agent.AddRemoteCandidate(hint); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
	}
	addLocals := func() string {
		t.Helper()
		var meshID string
		for _, ip := range []netip.Addr{mesh, netip.MustParseAddr("198.18.0.1")} {
			conn, err := base.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}
			local, err := ice.NewCandidateHost(&ice.CandidateHostConfig{
				Network: "udp", Component: 1, Address: ip.String(), Port: conn.LocalAddr().(*net.UDPAddr).Port,
			})
			if err != nil {
				t.Fatal(err)
			}
			var packet net.PacketConn = systemDirectConn{UDPConn: conn, target: end}
			if ip == mesh {
				meshID = local.ID()
				packet = meshSocket{UDPConn: conn}
			}
			if err = agent.AddVirtualCandidate(local, packet); err != nil {
				t.Fatal(err)
			}
		}
		return meshID
	}
	primary, secondary := newHint("sharktail"), newHint(directFoundation)
	if first == directFoundation {
		primary, secondary = secondary, primary
	}
	addHint(primary)
	addHint(secondary)
	addLocals()
	if got := len(agent.GetCandidatePairsStats()); got != 2 {
		t.Fatalf("late local candidates got %d pairs, want mesh and system", got)
	}
	addHint(secondary)
	if len(agent.GetCandidatePairsStats()) != 2 || len(agent.GetRemoteCandidatesStats()) != 1 {
		t.Fatal("replayed hint duplicated an ICE pair or remote candidate")
	}
	if err = agent.Restart("", ""); err != nil {
		t.Fatal(err)
	}
	// Reuse even the remote ID to make stale merge state observable.
	addHint(primary)
	meshID := addLocals()
	pairs := agent.GetCandidatePairsStats()
	if len(pairs) != 1 || (pairs[0].LocalCandidateID == meshID) != (first == "sharktail") {
		t.Fatal("restart did not limit the remaining hint to its own route")
	}
}
