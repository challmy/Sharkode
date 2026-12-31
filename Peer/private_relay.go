package peer

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strings"
	"time"

	"github.com/pion/transport/v5/stdnet"
	w "github.com/pion/webrtc/v4"
)

const nodeAttribute = "a=x-sharkode-node:"

var nodeID = regexp.MustCompile("^[A-Za-z0-9_-]{22}$")

type relayTicket struct {
	Node struct {
		ID, Address string
		Port, TLS   int
	}
	Username, Credential, Mode string
}
type relayOption struct {
	id     string
	server w.ICEServer
	only   bool
}

func parseRelay(raw string, retry bool) (*relayOption, error) {
	var t relayTicket
	bad := errors.New("invalid private relay ticket")
	if len(raw) > 2048 || json.Unmarshal([]byte(raw), &t) != nil {
		return nil, bad
	}
	n := t.Node
	ip, e := netip.ParseAddr(n.Address)
	if e != nil || !ip.Is4() || !publicMapping(ip) || !nodeID.MatchString(n.ID) || n.Port < 1024 || n.Port > 65535 || n.TLS != 0 && n.TLS != 443 && n.TLS != 5349 || t.Username == "" || t.Credential == "" {
		return nil, bad
	}
	urls := []string{fmt.Sprintf("turn:%s:%d?transport=udp", ip, n.Port), fmt.Sprintf("turn:%s:%d?transport=tcp", ip, n.Port)}
	if n.TLS > 0 {
		urls = append(urls, fmt.Sprintf("turns:%s:%d?transport=tcp", ip, n.TLS))
	}
	return &relayOption{n.ID, w.ICEServer{URLs: urls, Username: t.Username, Credential: t.Credential}, t.Mode == "only" || t.Mode == "first" && !retry}, nil
}

// Only a node identifier crosses signaling. Host credentials must come from the authenticated API.
func RelayNodeID(offer string) string {
	if len(offer) > 48000 {
		return ""
	}
	_, rest, ok := strings.Cut(offer, "\r\n"+nodeAttribute)
	if !ok {
		return ""
	}
	id, _, _ := strings.Cut(rest, "\r\n")
	if !nodeID.MatchString(id) {
		return ""
	}
	return id
}
func NewPrivateViewerLink(stun, scope, preference string, thorough bool, ticket string) (*Link, error) {
	o, e := parseRelay(ticket, thorough)
	if e != nil {
		return nil, e
	}
	base, e := stdnet.NewNet()
	if e != nil {
		return nil, e
	}
	role := noTCP
	if thorough && builtInPrimary(stun) && !o.only {
		role = viewerTCP
	}
	return configuredLink(stun, scope, preference, thorough, screenNetwork(base), role, false, o)
}
func NewPrivateAnswerLink(stun, offer, ticket string) (*Link, error) {
	full := strings.Contains(offer, "\r\n"+retryAttribute)
	o, e := parseRelay(ticket, full)
	if e != nil || o.id != RelayNodeID(offer) {
		return nil, errors.New("private relay changed")
	}
	base, e := stdnet.NewNet()
	if e != nil {
		return nil, e
	}
	return answerLinkOnNetwork(stun, offer, screenNetwork(base), o)
}
func (o *relayOption) apply(s *w.SettingEngine, cfg *w.Configuration) {
	if o.only {
		cfg.ICEServers = []w.ICEServer{o.server}
		cfg.ICETransportPolicy = w.ICETransportPolicyRelay
		s.SetRelayAcceptanceMinWait(0)
	} else {
		cfg.ICEServers = append(cfg.ICEServers, o.server)
		s.SetRelayAcceptanceMinWait(700 * time.Millisecond)
	}
}
func (p *Link) UsingPrivateRelay() bool {
	if p.node == "" {
		return false
	}
	pair, e := p.pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
	return e == nil && pair != nil && (pair.Local.Typ == w.ICECandidateTypeRelay || pair.Remote.Typ == w.ICECandidateTypeRelay)
}
