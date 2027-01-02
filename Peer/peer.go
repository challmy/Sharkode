// Package peer carries bounded, ordered preview messages over direct ICE/DTLS/SCTP.
// Private TURN is enabled only by an authenticated ticket.
package peer

import (
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/nack"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/stdnet"
	w "github.com/pion/webrtc/v4"
)

const maxMessage = 6 << 20
const label = "sharkode-preview-1"

type Link struct {
	node         string
	privateOnly  bool
	passive      *tcpBackup
	speaker      speakerLane
	network      *routeNet
	manual       tailnetTarget
	direct       directTarget
	wire         wireStats
	updates      exchangeState
	gatherOnce   sync.Once
	prepared     *localGather
	gatherErr    error
	offered      atomic.Bool
	thorough     bool
	planner      *pathPlanner
	vid          videoPath
	mic          *w.DataChannel
	micQ         chan []byte
	voice        voiceTransport
	input        *w.DataChannel
	inputQ       chan inputPacket
	pc           *w.PeerConnection
	mu           sync.Mutex
	sendMu       sync.Mutex
	rpcMu        sync.Mutex
	rpcFailed    bool
	dc           *w.DataChannel
	opened, done chan struct{}
	once         sync.Once
	incoming     chan []byte
	buf          []byte
	want         int
}

const routingAttribute = "a=x-sharkode-path:1\r\n"
const retryAttribute = "a=x-sharkode-gather:full\r\n"

func NewLink(stun, ifacePrefix string) (*Link, error) {
	return NewViewerLink(stun, ifacePrefix, "auto", false)
}

// Only accept a fixed hint from the paired viewer. The peer never supplies a server URL.
func NewAnswerLink(stun, offer string) (*Link, error) {
	base, err := stdnet.NewNet()
	if err != nil {
		return nil, err
	}
	return answerLinkOnNetwork(stun, offer, screenNetwork(base))
}

func answerLinkOnNetwork(stun, offer string, base transport.Net, relay ...*relayOption) (*Link, error) {
	bounded := len(offer) <= 48000
	full := bounded && strings.Contains(offer, "\r\n"+retryAttribute)
	p, err := configuredLink(stun, "", "auto", full, base, answerTCP(offer, full && builtInPrimary(stun)), bounded && (full || builtInPrimary(stun)) && strings.Contains(offer, "\r\n"+trickleAttribute), relay...)
	if err == nil && bounded {
		fixed := strings.Contains(offer, "\r\n"+directPortAttribute)
		if fixed || strings.Contains(offer, "\r\n"+directLoopbackAttribute) {
			p.network.directHost = &directHostLease{
				sockets: make(map[netip.Addr]*directHostSocket), onlyLoopback: !fixed,
			}
		}
	}
	return p, err
}

const primaryDNS = "gateway.example.invalid:443"
const primaryIPv6 = "[2408:4005:310:e400:79c8:f852:4988:f9c5]:443"
const primaryIPv4 = "192.0.2.45:443"

func builtInPrimary(stun string) bool {
	return stun == "stun:"+primaryIPv4 || stun == "stun:"+primaryDNS
}

func discoveryServers(stun string, thorough bool) []w.ICEServer {
	if stun == "" {
		return nil
	}
	servers := []w.ICEServer{{URLs: []string{stun}}}
	if builtInPrimary(stun) {
		servers = append(servers, w.ICEServer{URLs: []string{"stun:stun.l.google.com:19302"}})
		// Pion filters by address family before sending probes.
		servers = append(servers, w.ICEServer{URLs: []string{"stun:" + primaryIPv6}})
		if thorough {
			servers = append(servers,
				w.ICEServer{URLs: []string{"stun:stun.cloudflare.com:3478"}},
			)
		}
	}
	return servers
}

// NewViewerLink snapshots a local preference for one offer, including retries.
// The preference is never taken from the other endpoint.
func NewViewerLink(stun, ifacePrefix, preference string, thorough bool) (*Link, error) {
	base, err := stdnet.NewNet()
	if err != nil {
		return nil, err
	}
	role := noTCP
	if thorough && builtInPrimary(stun) && preference != "tailscale" {
		role = viewerTCP
	}
	return configuredLink(stun, ifacePrefix, preference, thorough, screenNetwork(base), role, false)
}

func linkOnNetwork(stun, ifacePrefix, preference string, thorough bool, base transport.Net) (*Link, error) {
	return newLinkOnNetwork(stun, ifacePrefix, preference, thorough, base, false)
}
func newLinkOnNetwork(stun, ifacePrefix, preference string, thorough bool, base transport.Net, mayMap bool) (*Link, error) {
	return configuredLink(stun, ifacePrefix, preference, thorough, base, noTCP, mayMap)
}
func configuredLink(stun, ifacePrefix, preference string, thorough bool, base transport.Net, role tcpRole, mayMap bool, relay ...*relayOption) (*Link, error) {
	var s w.SettingEngine
	only := len(relay) > 0 && relay[0].only
	if only {
		role = noTCP
		mayMap = false
		stun = ""
	}
	planner := newPathPlanner()
	network, err := networkForLink(base, ifacePrefix, planner)
	if err != nil {
		return nil, err
	}
	network.preference = preference
	if builtInPrimary(stun) {
		network.primary = stun
		network.cellular = strings.HasPrefix(ifacePrefix, "pdp_ip") || strings.HasPrefix(ifacePrefix, "=")
		network.fullHost = thorough && mayMap
	}
	s.SetNet(network)
	// Keep replay protection enabled and remember duplicates throughout the video reorder window.
	s.SetSRTPReplayProtectionWindow(videoRepairPackets)

	// Keep srflx sockets bound to the same interface set as the host candidates.
	s.SetInterfaceFilter(func(name string) bool { return matchesInterface(name, ifacePrefix) })
	if err = s.SetICERenomination(); err != nil {
		return nil, err
	}
	s.SetICETimeouts(5*time.Second, 25*time.Second, time.Second)
	if network.primary != "" {
		s.SetICEMaxBindingRequests(20)
	} else {
		s.SetICEMaxBindingRequests(12)
	}
	s.SetSrflxAcceptanceMinWait(100 * time.Millisecond)
	s.SetPrflxAcceptanceMinWait(150 * time.Millisecond)
	// Full discovery allows a fifth first-party request at 1.50 s.
	// Third-party endpoints keep the standard RTO and three sends.
	gather := 1200 * time.Millisecond
	if thorough {
		gather = 2100 * time.Millisecond
	}
	s.SetSTUNGatherTimeout(gather)
	// Mobile NAT may block one STUN destination. Race the existing alternate
	// on the first scoped cellular offer without starting relay or opening TCP.
	cfg := w.Configuration{ICEServers: discoveryServers(stun, thorough || mayMap || network.cellular && preference != "tailscale")}
	// An idle desktop may not advance the NACK history for seconds.
	// Never repeat a request for an obsolete frame indefinitely.
	if len(relay) > 0 {
		relay[0].apply(&s, &cfg)
	}
	media := new(w.MediaEngine)
	if err = media.RegisterDefaultCodecs(); err != nil {
		return nil, err
	}
	registry := new(interceptor.Registry)
	if err = w.RegisterDefaultInterceptorsWithOptions(media, registry, w.WithNackGeneratorOptions(nack.GeneratorMaxNacksPerPacket(2))); err != nil {
		return nil, err
	}
	passive := network.configureTCP(&s, network.tcpScopeFor(role))
	pc, e := w.NewAPI(w.WithSettingEngine(s), w.WithMediaEngine(media), w.WithInterceptorRegistry(registry)).NewPeerConnection(cfg)
	if e != nil {
		if passive != nil {
			_ = passive.Close()
		}
		return nil, e
	}
	if mayMap {
		network.lease = newPortSession(!thorough)
	}
	p := &Link{passive: passive, network: network, planner: planner, thorough: thorough, micQ: make(chan []byte, 48), voice: voiceTransport{wake: make(chan struct{}, 1)}, inputQ: make(chan inputPacket, 64), pc: pc, opened: make(chan struct{}), done: make(chan struct{}), incoming: make(chan []byte, 2)}
	if len(relay) > 0 {
		p.node = relay[0].id
		p.privateOnly = only
	}
	p.wire.origin = time.Now()
	p.vid.packets = make(chan receivedVideo, videoQueueSize)
	// Ask the host encoder for a clean frame on a path change. The initial
	// nomination already gets a keyframe from normal stream startup.
	var nominated atomic.Bool
	pc.SCTP().Transport().ICETransport().OnSelectedCandidatePairChange(func(*w.ICECandidatePair) {
		if passive != nil {
			passive.stopListening()
		}
		p.markTime(&p.wire.pair)
		if nominated.Swap(true) {
			p.vid.refresh.Store(true)
		}
	})
	pc.OnTrack(p.receiveVideo)
	pc.OnDataChannel(p.attach)
	pc.OnConnectionStateChange(func(state w.PeerConnectionState) {
		if state == w.PeerConnectionStateFailed || state == w.PeerConnectionStateClosed {
			go p.Close()
		}
	})
	return p, nil
}
func (p *Link) attach(d *w.DataChannel) {
	if d.Label() == speakerLabel {
		p.attachSpeaker(d, false)
		return
	}
	p.mu.Lock()
	if d.Label() == micLabel {
		if p.mic != nil {
			p.mu.Unlock()
			go d.Close()
			return
		}
		p.mic = d
		p.mu.Unlock()
		d.OnMessage(func(m w.DataChannelMessage) {
			if len(m.Data) == 0 || len(m.Data) > 700 {
				return
			}
			if p.voice.receive(d, m.Data, time.Now()) {
				return
			}
			select {
			case p.micQ <- m.Data:
			default:
				select {
				case <-p.micQ:
				default:
				}
				select {
				case p.micQ <- m.Data:
				default:
				}
			}
		})
		return
	}
	if d.Label() == "sharkode-input-1" {
		if p.input != nil {
			p.mu.Unlock()
			go d.Close()
			return
		}
		p.input = d
		p.mu.Unlock()
		d.OnMessage(func(m w.DataChannelMessage) {
			if len(m.Data) == 0 || len(m.Data) > 16384 {
				go d.Close()
				return
			}
			select {
			case p.inputQ <- inputPacket{m.Data, time.Now()}:
			default:
				go d.Close()
			}
		})
		return
	}
	if p.dc != nil || d.Label() != label {
		p.mu.Unlock()
		go p.Close()
		return
	}
	p.dc = d
	p.mu.Unlock()
	d.OnOpen(func() { close(p.opened) })
	d.OnClose(func() { go p.Close() })
	d.OnMessage(func(m w.DataChannelMessage) {
		b := m.Data
		if p.want == 0 {
			if len(b) < 4 {
				go p.Close()
				return
			}
			p.want = int(binary.BigEndian.Uint32(b))
			b = b[4:]
			if p.want <= 0 || p.want > maxMessage {
				go p.Close()
				return
			}
			p.buf = make([]byte, 0, p.want)
		}
		if len(b) == 0 || len(b) > p.want-len(p.buf) {
			go p.Close()
			return
		}
		p.buf = append(p.buf, b...)
		if len(p.buf) == p.want {
			if p.want >= 4 && string(p.buf[:4]) == "\x00SP1" {
				if p.want <= 49152 {
					now := time.Now()
					p.vid.enqueue(receivedVideo{p.buf, now, now}, false)
				}
				p.buf = nil
				p.want = 0
				return
			}
			if p.want == len(captureFailure) && string(p.buf) == captureFailure && p.canReportCapture() {
				p.wire.captureFailed.Store(true)
				p.buf = nil
				p.want = 0
				return
			}
			select {
			case p.incoming <- p.buf:
			default:
				go p.Close()
			}
			p.buf = nil
			p.want = 0
		}
	})
}
func usableMapping(c *w.ICECandidate) bool {
	if c == nil || c.Typ != w.ICECandidateTypeSrflx {
		return false
	}
	ip, err := netip.ParseAddr(c.Address)
	return err == nil && publicMapping(ip)
}

// Keep non-public candidates for connectivity checks, but do not let them
// shorten gathering or count as proof of a public mapping.
func publicMapping(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip.IsGlobalUnicast() && !ip.IsPrivate() && !shared4.Contains(ip) && !synthetic4.Contains(ip)
}

type localGather struct {
	kind    w.SDPType
	started time.Time
	ready   <-chan struct{}
	mapped  <-chan time.Time
}

func (p *Link) beginLocal(d w.SessionDescription) (*localGather, error) {
	// A secondary STUN timeout must not delay both offer and answer when
	// a public mapping is already available. Keep gathering for slower NICs.
	mapped := make(chan time.Time, 1)
	p.pc.OnICECandidate(func(c *w.ICECandidate) {
		if (!p.thorough || p.network.cellular) && usableMapping(c) {
			select {
			case mapped <- time.Now():
			default:
			}
		}
	})
	ready := w.GatheringCompletePromise(p.pc)
	started := time.Now()
	if e := p.pc.SetLocalDescription(d); e != nil {
		return nil, e
	}
	return &localGather{kind: d.Type, started: started, ready: ready, mapped: mapped}, nil
}

// Snapshot only when signalling actually starts. A warm viewer may already
// have gathered late addresses while waiting for the host's capabilities.
func (p *Link) finishLocal(g *localGather) (string, error) {
	grace, limit := 250*time.Millisecond, 2500*time.Millisecond
	if p.updates.requested {
		grace, limit = 0, 42*time.Millisecond
		// Give a cold mobile offer a chance to carry its public mapping.
		// Warm preparation time is already deducted below. Never hold answers.
		if g.kind == w.SDPTypeOffer && p.network.cellular && p.network.preference != "tailscale" {
			limit = 140 * time.Millisecond
		}
	}
	mapped := g.mapped
	if p.thorough && !p.updates.requested {
		mapped = nil
	}
	if !awaitCandidates(g.ready, mapped, p.done, grace, limit-time.Since(g.started)) {
		return "", errors.New("closed")
	}
	select {
	case <-p.done:
		return "", errors.New("closed")
	default:
	}
	l := p.pc.LocalDescription()
	// A registered loopback listener can receive checks without publishing its address.
	loopbackAnswer := g.kind == w.SDPTypeAnswer && p.network.directLoopbackReady.Load()
	if l == nil || (!p.updates.requested && !loopbackAnswer && !strings.Contains(l.SDP, "a=candidate:")) {
		return "", errors.New("no ICE candidates")
	}
	hints := ""
	if p.thorough && g.kind == w.SDPTypeOffer {
		hints = retryAttribute
	}
	if p.node != "" && g.kind == w.SDPTypeOffer {
		hints += nodeAttribute + p.node + "\r\n"
	}
	if p.updates.requested {
		p.startUpdates()
		hints += trickleAttribute
		if p.network != nil && p.network.tcp != nil && (g.kind == w.SDPTypeOffer || p.passive != nil) {
			hints += tcpAttribute
		}
	}
	if g.kind == w.SDPTypeOffer || p.planner.enabled.Load() {
		hints += routingAttribute
	}
	if g.kind == w.SDPTypeOffer {
		hints += p.direct.listenerRequest(p.network)
	} else if loopbackAnswer {
		hints += directLoopbackAttribute
	}
	if len(l.SDP)+len(hints) <= 48000 {
		return strings.Replace(l.SDP, "\r\nm=", "\r\n"+hints+"m=", 1), nil
	}
	return l.SDP, nil
}
func awaitCandidates(ready <-chan struct{}, mapped <-chan time.Time, done <-chan struct{}, grace, limit time.Duration) bool {
	deadline := time.NewTimer(limit)
	defer deadline.Stop()
	var early <-chan time.Time
	for {
		select {
		case <-ready:
			return true
		case <-done:
			return false
		case <-deadline.C:
			return true
		case at := <-mapped:
			remaining := time.Until(at.Add(grace))
			if remaining <= 0 {
				return true
			}
			mapped = nil
			extra := time.NewTimer(remaining)
			defer extra.Stop()
			early = extra.C
		case <-early:
			return true
		}
	}
}

// PrepareOffer gathers addresses without advertising a capability or
// starting the bounded candidate exchange. Call Offer once to consume it.
func (p *Link) PrepareOffer() error {
	select {
	case <-p.done:
		return errors.New("closed")
	default:
	}
	p.gatherOnce.Do(func() {
		d, e := p.pc.CreateDataChannel(label, nil)
		if e != nil {
			p.gatherErr = e
			return
		}
		p.attach(d)
		s, e := p.pc.CreateOffer(nil)
		if e != nil {
			p.gatherErr = e
			return
		}
		p.prepared, p.gatherErr = p.beginLocal(s)
	})
	return p.gatherErr
}

func (p *Link) Offer() (string, error) {
	if !p.offered.CompareAndSwap(false, true) {
		return "", errors.New("offer already consumed")
	}
	p.startDirectLookup()
	if e := p.PrepareOffer(); e != nil {
		return "", e
	}
	return p.finishLocal(p.prepared)
}
func (p *Link) Answer(offer string) (string, error) {
	if len(offer) > 48000 {
		return "", errors.New("invalid offer")
	}
	p.updates.requested = strings.Contains(offer, "\r\n"+trickleAttribute)
	p.planner.enabled.Store(strings.Contains(offer, "\r\n"+routingAttribute))
	if e := p.pc.SetRemoteDescription(w.SessionDescription{Type: w.SDPTypeOffer, SDP: offer}); e != nil {
		return "", e
	}
	if strings.Contains(offer, "m=video ") {
		if e := p.enableSender(); e != nil {
			return "", e
		}
	}
	s, e := p.pc.CreateAnswer(nil)
	if e != nil {
		return "", e
	}
	g, e := p.beginLocal(s)
	if e != nil {
		return "", e
	}
	return p.finishLocal(g)
}
func (p *Link) Accept(answer string) error {
	if len(answer) > 48000 {
		return errors.New("invalid answer")
	}
	lines := snapshotLines(answer, nil, true)
	p.finishDirectLookup()
	resolved := p.direct.hasResolvedAddress()
	trickle := p.updates.requested && strings.Contains(answer, "\r\n"+trickleAttribute)
	// ICE can start as soon as the answer is set. Give accepted direct
	// candidates time to enter the checklist without recording rejected ones.
	if resolved {
		p.network.setDirectPending(true)
		if pending := p.holdDirectRoutes(); pending != nil {
			defer p.network.installingDirect.CompareAndSwap(pending, nil)
		}
	}
	// Commit negotiated capabilities only after Pion accepts this answer.
	if err := p.pc.SetRemoteDescription(w.SessionDescription{Type: w.SDPTypeAnswer, SDP: answer}); err != nil {
		if resolved {
			p.network.setDirectPending(false)
		}
		return err
	}
	p.addTailnetCandidates(lines)
	if strings.Contains(answer, "\r\n"+directLoopbackAttribute) {
		p.network.peerLoopbackReady.Store(true)
	}
	p.addDirectCandidates(p.direct.candidates(p.network, lines))
	if resolved && (!trickle || p.direct.usesManualPort()) {
		p.network.setDirectPending(false)
	}
	if p.updates.requested && !trickle {
		p.updates.Lock()
		p.updates.enabled = false
		p.updates.Unlock()
	}
	if p.network != nil && p.network.tcp != nil {
		s := p.network.tcp
		s.mu.Lock()
		s.confirmed = trickle && strings.Contains(answer, "\r\n"+tcpAttribute)
		s.mu.Unlock()
	}
	p.planner.enabled.Store(strings.Contains(answer, "\r\n"+routingAttribute))
	return nil
}

// Poll the latched state before arming a timer. When both cases are
// readable, select can choose a timeout even for a long-open channel.
// Closure wins over readiness, including a channel closed while waiting.
func (p *Link) Ready(ms int) bool {
	select {
	case <-p.opened:
	default:
		if ms <= 0 {
			return false
		}
		timer := time.NewTimer(time.Duration(ms) * time.Millisecond)
		defer timer.Stop()
		select {
		case <-p.done:
			return false
		case <-p.opened:
		case <-timer.C:
			select {
			case <-p.opened:
			default:
				return false
			}
		}
	}
	select {
	case <-p.done:
		return false
	default:
		return true
	}
}

func (p *Link) Send(b []byte) error {
	if len(b) == 0 || len(b) > maxMessage || !p.Ready(1) {
		return errors.New("channel unavailable")
	}
	p.sendMu.Lock()
	defer p.sendMu.Unlock()
	select {
	case <-p.done:
		return errors.New("closed")
	default:
	}
	d := p.dc
	first := true
	for len(b) > 0 {
		n := min(16380, len(b))
		part := b[:n]
		if first {
			t := make([]byte, 4+n)
			binary.BigEndian.PutUint32(t, uint32(len(b)))
			copy(t[4:], part)
			part = t
			first = false
		}
		if d.BufferedAmount() > 8<<20 {
			return errors.New("channel congested")
		}
		if e := d.Send(part); e != nil {
			return e
		}
		b = b[n:]
	}
	return nil
}
func (p *Link) Read(ms int) ([]byte, error) {
	select {
	case b := <-p.incoming:
		return b, nil
	case <-p.done:
		return nil, errors.New("closed")
	case <-time.After(time.Duration(ms) * time.Millisecond):
		return nil, errors.New("peer timed out")
	}
}
func (p *Link) Route() string {
	t := p.pc.SCTP()
	if t == nil {
		return ""
	}
	pair, e := t.Transport().ICETransport().GetSelectedCandidatePair()
	if e != nil || pair == nil {
		return ""
	}
	iface := "unknown"
	ifs, _ := net.Interfaces()
	for _, i := range ifs {
		as, _ := i.Addrs()
		for _, a := range as {
			ip, _, _ := net.ParseCIDR(a.String())
			if ip != nil && (ip.Equal(net.ParseIP(pair.Local.Address)) || ip.Equal(net.ParseIP(pair.Local.RelatedAddress))) {
				iface = i.Name
			}
		}
	}
	route := iface + "/" + pair.Local.Typ.String() + "/" + pair.Remote.Typ.String()
	if pair.Local.Protocol == w.ICEProtocolTCP {
		route += "/tcp"
	}
	return route
}
func (p *Link) Close() {
	p.once.Do(func() {
		close(p.done)
		if p.network != nil && p.network.lease != nil {
			p.network.lease.cancel()
		}
		_ = p.pc.Close()
		if p.network != nil {
			p.network.releaseDirectHost()
		}
		if p.passive != nil {
			_ = p.passive.Close()
		}
	})
}

func (p *Link) OpenInput() error {
	d, e := p.pc.CreateDataChannel("sharkode-input-1", nil)
	if e == nil {
		p.attach(d)
	}
	return e
}
func (p *Link) InputReady() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.input != nil && p.input.ReadyState() == w.DataChannelStateOpen
}
func (p *Link) SendInput(b []byte) error {
	p.mu.Lock()
	d := p.input
	p.mu.Unlock()
	if d == nil || len(b) == 0 || len(b) > 16384 || d.BufferedAmount() > 32768 {
		return errors.New("input channel unavailable")
	}
	return d.Send(b)
}

// Stamp arrival before the Android worker drains queued receipts. Its next
// read may happen long after a gesture ended.
type inputPacket struct {
	data []byte
	at   time.Time
}

func (p *Link) ReadInput(ms int) ([]byte, error) {
	packet, err := p.readTimedInput(ms)
	return packet.data, err
}

func (p *Link) readTimedInput(ms int) (inputPacket, error) {
	select {
	case b := <-p.inputQ:
		return b, nil
	case <-p.done:
		return inputPacket{}, errors.New("closed")
	case <-time.After(time.Duration(ms) * time.Millisecond):
		return inputPacket{data: []byte{0}}, nil // idle tick for gomobile
	}
}

// Exchange is viewer-only on negotiated push streams. Never reuse the
// response channel after an ambiguous write or late response.
func (p *Link) Exchange(data []byte, ms int) ([]byte, error) {
	p.rpcMu.Lock()
	defer p.rpcMu.Unlock()
	if p.rpcFailed {
		return nil, errors.New("request channel retired")
	}
	p.rpcFailed = true
	if err := p.Send(data); err != nil {
		return nil, err
	}
	reply, err := p.Read(ms)
	if err == nil {
		p.rpcFailed = false
	}
	return reply, err
}
