package peer

import (
	"bytes"
	"encoding/binary"
	"github.com/pion/rtp"
	"slices"
	"testing"
	"time"
)

func TestSeparatedLossInOneBurst(t *testing.T) {
	// Two gaps, including sequence wrap. Drive the timer explicitly.
	p := &Link{done: make(chan struct{})}
	w := pictureWatch{link: p, nackSupported: true, gap: true, missing: []uint16{65534}, timer: time.NewTimer(time.Hour), due: time.Now().Add(time.Hour), fallback: time.Now().Add(2 * time.Hour)}
	defer w.stop()
	o := videoPacketOrder{started: true, next: 65534, pending: map[uint16]*rtp.Packet{65535: {}, 1: {}, 3: {}}}
	w.observe(&o, true, nil)
	// Late packet 0 cancels only its own request.
	o.pending[0] = &rtp.Packet{}
	w.observe(&o, true, nil)
	w.due = time.Now()
	_, got := w.expired()
	if !slices.Equal(got, []uint16{65534, 2}) {
		t.Fatalf("missing sequence numbers %v; want [65534 2]", got)
	}
}

func BenchmarkReorderBurst(b *testing.B) {
	var pkts [240]rtp.Packet
	for i := range pkts {
		pkts[i].SequenceNumber = uint16(i + 2)
		pkts[i].Payload = []byte{0x41}
	}
	pkts[0].Payload = append([]byte{6, 5, byte(len(tag))}, tag...)
	end := time.Now().Add(time.Hour)
	for b.Loop() {
		o := videoPacketOrder{started: true, next: 1, repairUntil: end}
		for i := range pkts {
			o.accept(&pkts[i], func(*rtp.Packet) {})
		}
	}
}

func TestAdaptiveRepairBounds(t *testing.T) {
	p := &Link{planner: newPathPlanner()}
	now := time.Now()
	for _, tc := range []struct{ rtt, ms time.Duration }{{0, 60}, {5, 60}, {80, 110}, {300, 120}} {
		p.planner.timing.record(now, tc.rtt*time.Millisecond)
		if v := p.repairBudget(now); v != tc.ms*time.Millisecond {
			t.Fatalf("%v: %v", tc, v)
		}
	}
	if p.repairBudget(now.Add(6*time.Second)) != gapRepairBudget {
		t.Fatal("stale sample")
	}
	p.planner.change.Store(&now)
	if p.repairBudget(now) != gapRepairBudget {
		t.Fatal("old network")
	}
}
func TestSelectedTimingPublished(t *testing.T) {
	h, v, _ := openingPair(t)
	if h.planner.timing.sample.Load() == nil || v.planner.timing.sample.Load() == nil {
		t.Fatal("selected ICE timing unavailable")
	}
}
func TestAudioAfterStall(t *testing.T) {
	p := &Link{done: make(chan struct{})}
	q := make(chan speakerBlock, 5)
	p.speaker.queue = q
	old := time.Now().Add(-time.Second)
	q <- speakerBlock{[]byte{0, 0, 0, 0, 0, 0, 0, 1, 7, 8}, old}
	q <- speakerBlock{[]byte{0, 0, 0, 0, 0, 0, 0, 1, 1}, old}
	q <- speakerBlock{[]byte{0, 0, 0, 0, 0, 0, 0, 1, 4, 5}, time.Now()}
	for _, want := range [][]byte{{1}, {4, 5}} {
		b, e := p.ReadSpeaker(1, 30)
		if e != nil || !slices.Equal(b, want) {
			t.Fatalf("got %v, %v", b, e)
		}
	}
}
func TestTerminalRetryBounded(t *testing.T) {
	p := &Link{done: make(chan struct{})}
	p.wire.origin = time.Now()
	w := pictureWatch{link: p, timer: time.NewTimer(time.Hour)}
	defer w.stop()
	for i := 0; i < 2; i++ {
		w.due = time.Now()
		if refresh, _ := w.expired(); !refresh || w.quietRetry != (i == 0) {
			t.Fatal("retry", i)
		}
	}
	if !w.due.IsZero() {
		t.Fatal("continues retrying")
	}
	w.due = time.Now()
	w.expired()
	w.observe(&videoPacketOrder{}, false, nil)
	if !w.due.IsZero() || w.quietRetry {
		t.Fatal("feedback after recovery")
	}
}

// Both endpoints run real ICE/DTLS/SRTP. Drop one encrypted video datagram
// on a synthetic path with 40 ms in each direction. No substitute frame.
func TestAdaptiveCellularRetransmit(t *testing.T) {
	stats := &probeStats{}
	v, h, _ := startLab(t, "auto", 40, 110, false, stats, stats)
	for i, size := range []int{1400, 160000, 2500, 360000, 2500} {
		b := binary.BigEndian.AppendUint32(nil, uint32(size+1))
		kind := byte(0x65)
		if i == 2 || i == 4 {
			kind = 0x41
		}
		b = append(b, kind)
		b = append(b, bytes.Repeat([]byte{0xd2}, size)...)
		if i == 1 || i == 3 {
			stats.dropVideoOnce.Store(true)
		}
		if err := h.WriteVideo([]byte{byte(i)}, b, int64(i+1)*3000); err != nil {
			t.Fatal(err)
		}
		out, err := v.ReadVideo(1000)
		if err != nil || len(out) < 5 || out[4] != byte(i) || !bytes.Equal(out[5:], b) {
			t.Fatalf("frame %d: %v %s", i, err, v.VideoDiagnostics())
		}
	}
	t.Log(v.repairBudget(time.Now()), v.VideoDiagnostics())
	if stats.dropVideoOnce.Load() || v.wire.nackCount.Load() < 2 || v.wire.refreshCount.Load() != 0 {
		t.Fatal("expected retransmission without requesting a new keyframe")
	}
}
