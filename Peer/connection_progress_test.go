package peer

import (
	"encoding/json"
	w "github.com/pion/webrtc/v4"
	"net/netip"
	"testing"
)

func TestConnectionProgress(t *testing.T) {
	_, viewer, _ := openingPair(t)
	var rows map[string]progressRow
	raw := viewer.ConnectionProgress()
	if json.Unmarshal([]byte(raw), &rows) != nil {
		t.Fatal(raw)
	}
	for _, row := range rows {
		if row.Phase == 4 && row.MS > 0 {
			return
		}
	}
	t.Fatalf("missing selected RTT %s", raw)
}
func TestConnectionKinds(t *testing.T) {
	r := &routeNet{overlay: map[netip.Addr]bool{netip.MustParseAddr("100.68.0.3"): true}}
	if r.pathKind(w.ICECandidateStats{IP: "100.68.0.4", CandidateType: w.ICECandidateTypeHost}, w.ICECandidateStats{IP: "100.95.2.1", CandidateType: w.ICECandidateTypeHost}) == "mesh" {
		t.Fatal("misidentified carrier NAT")
	}
	for _, v := range [][3]string{{"10.1.0.1", "192.168.1.3", "lan"}, {"100.68.0.3", "100.95.2.1", "mesh"}, {"2001:db8::1", "2001:db8::2", "v6"}, {"192.168.1.1", "192.0.2.4", "v4"}} {
		a := w.ICECandidateStats{IP: v[0], CandidateType: w.ICECandidateTypeHost}
		b := w.ICECandidateStats{IP: v[1], CandidateType: w.ICECandidateTypeHost}
		if r.pathKind(a, b) != v[2] {
			t.Fatal(v[2])
		}
	}
}

func TestConnectionProgressMarksOnlySelectedManualUDP(t *testing.T) {
	r := &routeNet{preference: "native"}
	r.recordDirectEndpoint(netip.MustParseAddrPort("203.0.113.10:52918"))
	for _, tc := range []struct {
		name, chosen, protocol string
		state                  w.StatsICECandidatePairState
		port                   int32
		kind                   w.ICECandidateType
		want                   string
	}{
		{"selected", "pair", "udp", w.StatsICECandidatePairStateSucceeded, 52918, w.ICECandidateTypeHost, `{"v4":{"phase":4,"ms":18,"manual":true}}`},
		{"available", "", "udp", w.StatsICECandidatePairStateSucceeded, 52918, w.ICECandidateTypeHost, `{"v4":{"phase":3,"ms":18}}`},
		{"probing", "pair", "udp", w.StatsICECandidatePairStateInProgress, 52918, w.ICECandidateTypeHost, `{"v4":{"phase":2,"ms":0}}`},
		{"different port", "pair", "udp", w.StatsICECandidatePairStateSucceeded, 4000, w.ICECandidateTypeHost, `{"v4":{"phase":4,"ms":18}}`},
		{"TCP", "pair", "tcp", w.StatsICECandidatePairStateSucceeded, 52918, w.ICECandidateTypeHost, `{"v4":{"phase":4,"ms":18}}`},
		{"relay", "pair", "udp", w.StatsICECandidatePairStateSucceeded, 52918, w.ICECandidateTypeRelay, `{"private":{"phase":4,"ms":18}}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			report := w.StatsReport{
				"local":  w.ICECandidateStats{IP: "192.0.2.1", Protocol: tc.protocol, CandidateType: w.ICECandidateTypeHost},
				"remote": w.ICECandidateStats{IP: "203.0.113.10", Protocol: tc.protocol, Port: tc.port, CandidateType: tc.kind},
				"pair": w.ICECandidatePairStats{
					ID: "pair", LocalCandidateID: "local", RemoteCandidateID: "remote", State: tc.state, CurrentRoundTripTime: .018,
				},
			}
			got, err := json.Marshal(r.connectionRows(report, tc.chosen))
			if err != nil || string(got) != tc.want {
				t.Fatalf("progress = %s, want %s (%v)", got, tc.want, err)
			}
		})
	}
}
