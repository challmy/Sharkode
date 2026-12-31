package peer

import (
	"encoding/json"
	"math"
	"net/netip"

	w "github.com/pion/webrtc/v4"
)

// Report route status and ICE round trip without exposing addresses or IDs.
type progressRow struct {
	Phase  int  `json:"phase"`
	MS     int  `json:"ms"`
	Manual bool `json:"manual,omitempty"`
}

func (r *routeNet) pathKind(a, b w.ICECandidateStats) string {
	if a.CandidateType == w.ICECandidateTypeRelay || b.CandidateType == w.ICECandidateTypeRelay {
		return "private"
	}
	local, le := netip.ParseAddr(a.IP)
	remote, re := netip.ParseAddr(b.IP)
	if le != nil || re != nil {
		return "peer"
	}
	hosts := a.CandidateType == w.ICECandidateTypeHost && b.CandidateType == w.ICECandidateTypeHost
	if r != nil && r.overlay[local.Unmap()] {
		if overlayAddress(remote) {
			return "mesh"
		}
		if r.owned[local.Unmap()] {
			if node, ok := r.embedded.(*tailnetNode); ok && node != nil && node.allowsDestination(remote) {
				return "mesh"
			}
		}
	}
	private := func(ip netip.Addr) bool { return ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLoopback() }
	if hosts && private(local) && private(remote) {
		return "lan"
	}
	if remote.Is6() && !remote.Is4In6() {
		return "v6"
	}
	return "v4"
}

func (r *routeNet) connectionRows(report w.StatsReport, chosen string) map[string]progressRow {
	rows := map[string]progressRow{}
	for _, s := range report {
		p, ok := s.(w.ICECandidatePairStats)
		if !ok {
			continue
		}
		a, ok := report[p.LocalCandidateID].(w.ICECandidateStats)
		if !ok {
			continue
		}
		b, ok := report[p.RemoteCandidateID].(w.ICECandidateStats)
		if !ok {
			continue
		}
		k := r.pathKind(a, b)
		var row progressRow
		switch p.State {
		case w.StatsICECandidatePairStateFailed:
			row.Phase = 1
		case w.StatsICECandidatePairStateInProgress:
			row.Phase = 2
		case w.StatsICECandidatePairStateSucceeded:
			row.Phase = 3
			if p.ID == chosen {
				row.Phase = 4
				row.Manual = r != nil && b.Protocol == "udp" &&
					a.CandidateType != w.ICECandidateTypeRelay && b.CandidateType != w.ICECandidateTypeRelay &&
					r.directEndpointAllowed(a.IP, b.IP, int(b.Port))
			}
			if p.CurrentRoundTripTime > 0 {
				row.MS = max(1, int(math.Round(1000*p.CurrentRoundTripTime)))
			}
		default:
			continue
		}
		old := rows[k]
		if row.Phase > old.Phase || (row.Phase == old.Phase && row.MS > 0 && (old.MS == 0 || row.MS < old.MS)) {
			rows[k] = row
		}
	}
	return rows
}

// ConnectionProgress reads existing probes. This never initiates a new check.
func (p *Link) ConnectionProgress() string {
	t := p.pc.SCTP()
	if t == nil || t.Transport() == nil {
		return "{}"
	}
	selected, _ := t.Transport().ICETransport().GetSelectedCandidatePairStats()
	data, _ := json.Marshal(p.network.connectionRows(p.pc.GetStats(), selected.ID))
	return string(data)
}
