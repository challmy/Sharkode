package peer

import (
	"net"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pion/logging"
	"github.com/pion/stun/v4"
	"github.com/pion/transport/v5"
	"github.com/pion/transport/v5/vnet"
)

type probeStats struct {
	requests      [2]atomic.Int32
	dropSuccess   atomic.Bool
	dropVideoOnce atomic.Bool
}
type pathLab struct {
	stats *probeStats
	transport.Net
	ifs    []*transport.Interface
	delays *[2]atomic.Int64
}

func (l pathLab) Interfaces() ([]*transport.Interface, error) { return l.ifs, nil }

type labSocket struct {
	stats *probeStats
	transport.UDPConn
	lane  int
	delay *atomic.Int64
	mu    sync.Mutex
	tail  chan struct{}
}

func (s *labSocket) WriteTo(b []byte, dst net.Addr) (int, error) {
	delay := s.delay.Load()
	if delay < 0 || int(dst.(*net.UDPAddr).IP.To4()[3])/100 != s.lane {
		return len(b), nil
	}
	if s.stats != nil && len(b) > 500 && b[0]>>6 == 2 && b[1]&127 >= 96 && s.stats.dropVideoOnce.CompareAndSwap(true, false) {
		return len(b), nil
	}
	if s.stats != nil && stun.IsMessage(b) {
		msg := stun.Message{Raw: b}
		if msg.Decode() == nil {
			if msg.Type == stun.BindingRequest {
				s.stats.requests[s.lane].Add(1)
			}
			if s.lane == 0 && msg.Type == stun.BindingSuccess && s.stats.dropSuccess.CompareAndSwap(true, false) {
				return len(b), nil
			}
		}
	}
	packet := slices.Clone(b)
	// Equal-delay timers may fire in reverse order. Model a FIFO link so the
	// first packet of the very first frame cannot overtake its metadata.
	s.mu.Lock()
	prev, done := s.tail, make(chan struct{})
	s.tail = done
	s.mu.Unlock()
	time.AfterFunc(time.Duration(delay)*time.Millisecond, func() {
		if prev != nil {
			<-prev
		}
		_, _ = s.UDPConn.WriteTo(packet, dst)
		close(done)
	})
	return len(b), nil
}
func (l pathLab) ListenUDP(network string, addr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := l.Net.ListenUDP(network, addr)
	if err != nil {
		return nil, err
	}
	lane := int(addr.IP.To4()[3]) / 100
	return &labSocket{stats: l.stats, UDPConn: c, lane: lane, delay: &l.delays[lane]}, nil
}
func labInterface(name string, ips ...string) *transport.Interface {
	iface := transport.NewInterface(net.Interface{Name: name, Flags: net.FlagUp, MTU: 1500})
	for _, ip := range ips {
		iface.AddAddress(&net.IPNet{IP: net.ParseIP(ip), Mask: net.CIDRMask(24, 32)})
	}
	return iface
}

func startLab(t *testing.T, mode string, lanDelay, meshDelay int64, legacy bool, monitors ...*probeStats) (*Link, *Link, *[2]atomic.Int64) {
	t.Helper()
	r, err := vnet.NewRouter(&vnet.RouterConfig{CIDR: "100.80.0.0/24", LoggerFactory: logging.NewDefaultLoggerFactory()})
	if err != nil {
		t.Fatal(err)
	}
	var delays [2]atomic.Int64
	delays[0].Store(lanDelay)
	delays[1].Store(meshDelay)
	endpoint := func(lan, mesh, preference string) *Link {
		n, e := vnet.NewNet(&vnet.NetConfig{StaticIPs: []string{lan, mesh}})
		if e != nil {
			t.Fatal(e)
		}
		if e = r.AddNet(n); e != nil {
			t.Fatal(e)
		}
		var stats *probeStats
		if len(monitors) == 2 {
			stats = monitors[0]
			if strings.HasSuffix(lan, ".2") {
				stats = monitors[1]
			}
		}
		l, e := linkOnNetwork("", "", preference, false, pathLab{stats, n, []*transport.Interface{labInterface("en0", lan), labInterface("tailscale0", mesh)}, &delays})
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(l.Close)
		return l
	}
	a := endpoint("100.80.0.1", "100.80.0.101", mode)
	b := endpoint("100.80.0.2", "100.80.0.102", "auto")
	if err = r.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = r.Stop() })
	if err = a.EnableVideoReceiver(); err != nil {
		t.Fatal(err)
	}
	o, err := a.Offer()
	if err != nil {
		t.Fatal(err)
	}
	ans, err := b.Answer(o)
	if err != nil {
		t.Fatal(err)
	}
	if legacy {
		ans = strings.ReplaceAll(ans, routingAttribute, "")
	}
	if err = a.Accept(ans); err != nil || !a.Ready(5000) || !b.Ready(5000) {
		t.Fatalf("handshake %v", err)
	}
	return a, b, &delays
}
func selected(l *Link) string {
	pair, e := l.pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
	if e != nil || pair == nil {
		return ""
	}
	return pair.Local.Address
}

func TestManualNomination(t *testing.T) {
	for _, tc := range []struct {
		mode             string
		lan, mesh        int64
		legacy, wantMesh bool
	}{
		{"native", 30, 2, false, false},
		{"tailscale", 2, 30, false, true},
		{"tailscale", 2, 30, true, true},
		{"tailscale", 2, -1, false, false},
		{"native", -1, 2, false, true},
		{"unknown", 2, 170, false, false},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			a, b, _ := startLab(t, tc.mode, tc.lan, tc.mesh, tc.legacy)
			wantA, wantB := "100.80.0.1", "100.80.0.2"
			if tc.wantMesh {
				wantA, wantB = "100.80.0.101", "100.80.0.102"
			}
			if selected(a) != wantA || selected(b) != wantB {
				t.Fatalf("wanted %s %s, got %s %s", wantA, wantB, selected(a), selected(b))
			}
			if tc.legacy && a.planner.enabled.Load() {
				t.Fatal("unexpected live switching")
			}
		})
	}
}

// Two isolated simulated paths. Use real ICE, DTLS, SCTP and the same data
// channel throughout, including the failure of the second path.
func TestLivePathSelection(t *testing.T) {
	a, b, delays := startLab(t, "auto", 3, 170, false)
	wait := func(x, y string, budget time.Duration) {
		start := time.Now()
		for selected(a) != x || selected(b) != y {
			if time.Since(start) > budget {
				t.Fatalf("wanted %s/%s, got %s/%s", x, y, selected(a), selected(b))
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Logf("both endpoints on %s/%s after %v", x, y, time.Since(start))
	}
	measure := func() time.Duration {
		var times []time.Duration
		for i := 0; i < 5; i++ {
			start := time.Now()
			for _, pair := range [][2]*Link{{a, b}, {b, a}} {
				if e := pair[0].Send([]byte("ping")); e != nil {
					t.Fatal(e)
				}
				if data, e := pair[1].Read(1500); e != nil || string(data) != "ping" {
					t.Fatalf("data: %q %v", data, e)
				}
			}
			times = append(times, time.Since(start))
		}
		slices.Sort(times)
		return times[2]
	}
	wait("100.80.0.1", "100.80.0.2", time.Second)
	delays[0].Store(35)
	delays[1].Store(2)
	// Check the same SRTP track and frame metadata before and after both moves.
	video := func(seq byte) {
		nal := []byte{0, 0, 0, 3, 0x65, seq, 0x80}
		if e := b.WriteVideo([]byte{seq}, nal, int64(seq)*3000); e != nil {
			t.Fatal(e)
		}
		data, e := a.ReadVideo(1200)
		if e != nil || !slices.Equal(data, append([]byte{0, 0, 0, 1, seq}, nal...)) {
			t.Fatalf("video %d: %x %v", seq, data, e)
		}
	}
	video(1)
	before := measure()
	wait("100.80.0.101", "100.80.0.102", 11*time.Second)
	video(2)
	after := measure()
	if !b.TakeVideoRefresh() {
		t.Fatal("path switch did not request a keyframe")
	}
	t.Logf("median round trip before %s after %s", before, after)
	if after >= before {
		t.Fatal("did not improve")
	}
	delays[1].Store(-1)
	wait("100.80.0.1", "100.80.0.2", 6*time.Second)
	video(3)
	t.Logf("recovered median %v", measure())
	if !b.TakeVideoRefresh() {
		t.Fatal("recovery did not request a keyframe")
	}
}

// Measure the receiver, not only ICE state. Leave one ordered channel open
// across a blackhole and check continuity of the same SRTP video track.
// NALs exercise framing, not device decoding or the physical display.
func TestStreamRecovery(t *testing.T) {
	for _, hint := range []bool{false, true} {
		name := "unannounced"
		if hint {
			name = "network-change"
		}
		t.Run(name, func(t *testing.T) { streamRecovery(t, hint) })
	}
}
func streamRecovery(t *testing.T, hint bool) {
	a, b, d := startLab(t, "auto", 3, 20, false)
	if selected(a) != "100.80.0.1" {
		t.Fatal("wrong initial route")
	}
	time.Sleep(3200 * time.Millisecond)
	lossAt := time.Now()
	// Short loss while the desktop is static should not cause a route change.
	d[0].Store(-1)
	time.Sleep(190 * time.Millisecond)
	d[0].Store(3)
	time.Sleep(1250 * time.Millisecond)
	if selected(a) != "100.80.0.1" || selected(b) != "100.80.0.2" {
		t.Fatal("premature switch", time.Since(lossAt))
	}
	if err := a.Send([]byte("before")); err != nil {
		t.Fatal(err)
	}
	if msg, err := b.Read(1000); err != nil || string(msg) != "before" {
		t.Fatal("control", err)
	}
	var last time.Time
	tick := time.NewTicker(time.Second / 30)
	defer tick.Stop()
	for seq := 1; seq < 172; seq++ {
		<-tick.C
		if seq == 11 {
			d[0].Store(-1)
			lossAt = time.Now()
			if hint {
				a.NetworkChanged()
				a.NetworkChanged()
			}
		}
		nal := []byte{0, 0, 0, 3, 0x65, byte(seq), 0x80}
		if err := b.WriteVideo([]byte{byte(seq)}, nal, int64(seq)*3000); err != nil {
			t.Fatal(err)
		}
		data, err := a.ReadVideo(28)
		if err == nil && slices.Equal(data, []byte{0}) {
			continue
		}
		if err != nil || len(data) != 12 || !slices.Equal(data[5:], []byte{0, 0, 0, 3, 0x65, data[4], 0x80}) {
			t.Fatalf("invalid video: %x %v", data, err)
		}
		if data[4] < 11 {
			last = time.Now()
			continue
		}
		if last.IsZero() || selected(a) != "100.80.0.101" || selected(b) != "100.80.0.102" {
			t.Fatal("video continuity", last, selected(a), selected(b))
		}
		t.Logf("first new frame after %v, receive gap %v, frame %d", time.Since(lossAt), time.Since(last), data[4])
		if err := a.Send([]byte("after")); err != nil {
			t.Fatal(err)
		}
		if msg, err := b.Read(1200); err != nil || string(msg) != "after" {
			t.Fatal("duplicate or missing control", string(msg), err)
		}
		return
	}
	t.Fatal("no frame delivered after failure")
}

// A single lost STUN reply on an otherwise healthy link must not switch
// or trigger a new stream. Verify it actually went missing (not a timed
// blackhole that happened to fall between checks).
func TestIsolatedMissAndIdle(t *testing.T) {
	phone, host := new(probeStats), new(probeStats)
	a, b, _ := startLab(t, "auto", 2, 22, false, phone, host)
	time.Sleep(3400 * time.Millisecond)
	count := func() int32 { return phone.requests[0].Load() + phone.requests[1].Load() }
	idle := count()
	time.Sleep(3100 * time.Millisecond)
	healthy := count() - idle
	if healthy > 5 || healthy < 2 {
		t.Fatalf("unexpected idle STUN volume %d", healthy)
	}
	host.dropSuccess.Store(true)
	start := count()
	for range 20 {
		a.NetworkChanged()
	}
	time.Sleep(1050 * time.Millisecond)
	if host.dropSuccess.Load() {
		t.Fatal("missing loss injection")
	}
	if selected(a) != "100.80.0.1" || selected(b) != "100.80.0.2" || a.TakeVideoRefresh() || b.TakeVideoRefresh() {
		t.Fatal("spurious handover")
	}
	if count()-start > 6 {
		t.Fatal("network burst not coalesced")
	}
	t.Logf("idle requests %d in 3.1s, burst and one lost response %d, 0 switches", healthy, count()-start)
}
