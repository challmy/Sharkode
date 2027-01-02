package peer

import (
	"bytes"
	"encoding/binary"
	"testing"
	"time"

	"github.com/pion/transport/v5/stdnet"
)

func openingPair(t *testing.T) (*Link, *Link, *lossNet) {
	t.Helper()
	base, err := stdnet.NewNet()
	if err != nil {
		t.Fatal(err)
	}
	n := &lossNet{Net: base}
	host, err := linkOnNetwork("", "", "auto", false, n)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(host.Close)
	viewer, err := NewLink("", "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(viewer.Close)
	viewer.EnableTrickle()
	if err = viewer.EnableVideoReceiver(); err != nil {
		t.Fatal(err)
	}
	offer, err := viewer.Offer()
	if err != nil {
		t.Fatal(err)
	}
	answer, err := host.Answer(offer)
	if err != nil {
		t.Fatal(err)
	}
	if err = viewer.Accept(answer); err != nil || !viewer.Ready(4000) || !host.Ready(4000) {
		t.Fatal("channel not ready", err)
	}
	return host, viewer, n
}

// Drop every SRTP packet of a small, independent first picture. Leave ICE,
// DTLS, control, and feedback untouched. No packet follows to reveal a gap.
func TestMissingWholeFirstPicture(t *testing.T) {
	host, viewer, n := openingPair(t)
	verifyOpeningLoss(t, viewer, host, n)
}

func verifyOpeningLoss(t *testing.T, viewer, host *Link, n *lossNet) {
	t.Helper()
	n.dropAllVideo.Store(true)
	idr := binary.BigEndian.AppendUint32(nil, 2601)
	idr = append(idr, 0x65)
	idr = append(idr, bytes.Repeat([]byte{0xB1}, 2600)...)
	if err := host.WriteVideo([]byte{1}, idr, 1000); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	if data, err := viewer.ReadVideoTimed(600); err != nil || len(data) > 1 || viewer.FirstPacketAge() != -1 || n.dropped.Load() == 0 {
		t.Fatal("drop fixture", err, len(data), n.dropped.Load())
	}
	n.dropAllVideo.Store(false)
	for !host.TakeVideoRefresh() {
		if time.Since(start) > 1200*time.Millisecond {
			t.Fatal("no request for missing first picture", viewer.VideoDiagnostics())
		}
		time.Sleep(5 * time.Millisecond)
	}
	sent := time.Duration(viewer.wire.lastRefresh.Load()-viewer.vid.openingRead.Load()) * time.Microsecond
	if sent < 500*time.Millisecond || sent > 1000*time.Millisecond {
		t.Fatal("unexpected first request time", sent)
	}
	t.Log("first request", sent)
	if err := host.WriteVideo([]byte{2}, idr, 1001); err != nil {
		t.Fatal(err)
	}
	got, err := viewer.ReadVideo(500)
	if err != nil || len(got) < 5 || got[4] != 2 || !bytes.Equal(got[5:], idr) {
		t.Fatalf("invalid replacement: %v, length %d", err, len(got))
	}
	if viewer.FirstPacketAge() < 0 || !viewer.Ready(100) || viewer.wire.refreshCount.Load() != 1 {
		t.Fatal("wrong delivery", viewer.VideoDiagnostics())
	}
	if _, err = viewer.ReadVideo(610); err != nil || host.TakeVideoRefresh() || viewer.wire.refreshCount.Load() != 1 {
		t.Fatal("idle picture triggered another request", err)
	}
}

func TestOpeningRefreshBounded(t *testing.T) {
	host, viewer, _ := openingPair(t)
	// No read yet, so even a fully established idle link must not ask for video.
	time.Sleep(510 * time.Millisecond)
	if host.TakeVideoRefresh() || viewer.vid.openingRead.Load() != 0 {
		t.Fatal("unsolicited feedback")
	}
	for i, wait := range []int{660, 640, 750, 500} {
		got, err := viewer.ReadVideo(wait)
		want := int64(min(i+1, 3))
		if err != nil || len(got) != 1 || got[0] != 0 || host.TakeVideoRefresh() != (i < 3) || viewer.wire.refreshCount.Load() != want {
			t.Fatal("unanswered feedback", i, err, viewer.VideoDiagnostics())
		}
		if viewer.FirstPacketAge() != -1 || viewer.wire.ssrc.Load() != 0 || !viewer.Ready(50) {
			t.Fatal("video statistics changed without RTP")
		}
	}
}

func TestOpeningRefreshSuppressed(t *testing.T) {
	host, viewer, _ := openingPair(t)
	host.ReportCaptureFailure()
	if err := host.Send([]byte("after")); err != nil {
		t.Fatal(err)
	}
	if msg, err := viewer.Read(1500); err != nil || string(msg) != "after" || !viewer.CaptureFailed() {
		t.Fatal("missing capture failure", err)
	}
	if _, err := viewer.ReadVideo(630); err != nil || viewer.wire.refreshCount.Load() != 0 || host.TakeVideoRefresh() {
		t.Fatal("requested video after capture failure", err)
	}
}

func TestOpeningRefreshCloseAndExpiry(t *testing.T) {
	host, viewer, _ := openingPair(t)
	now := time.Now()
	if viewer.openingDeadline(now) != 500*time.Millisecond || viewer.openingDeadline(now.Add(2100*time.Millisecond)) != 0 {
		t.Fatal("late reader incorrectly scheduled repair")
	}
	viewer.Close()
	if viewer.openingDeadline(now.Add(750*time.Millisecond)) != 0 || viewer.wire.refreshCount.Load() != 0 || host.TakeVideoRefresh() {
		t.Fatal("requested video after close or timeout")
	}
}

// ICE and the data channel fit, but a tunnel silently drops large SRTP
// datagrams. Never change the test path or the encoded frame during recovery.
func TestOpeningSmallDatagramPath(t *testing.T) {
	host, viewer, n := openingPair(t)
	n.limitVideo.Store(1000)
	idr := binary.BigEndian.AppendUint32(nil, 5001)
	idr = append(idr, 0x65)
	idr = append(idr, bytes.Repeat([]byte{0xB1}, 5000)...)
	start := time.Now()
	for i := 1; i <= 5; i++ {
		if err := host.WriteVideo([]byte{byte(i)}, idr, int64(3000*i)); err != nil {
			t.Fatal(err)
		}
		for {
			got, err := viewer.ReadVideoTimed(60)
			if err != nil {
				t.Fatal(err)
			}
			if len(got) > 1 {
				if n.dropped.Load() == 0 || len(got) != 21+len(idr) || got[20] != byte(i) || !bytes.Equal(got[21:], idr) {
					t.Fatal("incorrect recovery", i, len(got))
				}
				t.Log("clean frame", i, "after", time.Since(start))
				lost := n.dropped.Load()
				for seq := 10; seq < 42; seq++ {
					if err := host.WriteVideo([]byte{byte(seq)}, idr, int64(3000*seq)); err != nil {
						t.Fatal(err)
					}
					frame, err := viewer.ReadVideo(500)
					if err != nil || len(frame) != 5+len(idr) || frame[4] != byte(seq) || !bytes.Equal(frame[5:], idr) {
						t.Fatal("lost follow-up", seq, err)
					}
				}
				if n.dropped.Load() != lost {
					t.Fatal("continued oversized traffic")
				}
				return
			}
			if time.Since(start) > 3*time.Second {
				t.Fatal("no usable picture", i)
			}
			if host.TakeVideoRefresh() {
				break
			}
		}
	}
	t.Fatal("exhausted recovery")
}

func TestDatagramHysteresis(t *testing.T) {
	var d datagramRecovery
	now := time.Now()
	for _, x := range []int{0, 1, 40, 170, 4000} {
		d.feedback(now.Add(time.Duration(x) * time.Millisecond))
		if d.payloadSize(now.Add(time.Duration(x)*time.Millisecond)) != 1140 {
			t.Fatal("isolated feedback", x)
		}
	}
	now = now.Add(4500 * time.Millisecond)
	d.feedback(now)
	for _, hold := range []time.Duration{15 * time.Second, time.Minute, 4 * time.Minute, 5 * time.Minute, 5 * time.Minute} {
		d.feedback(now.Add(time.Second))
		if d.payloadSize(now.Add(hold-time.Millisecond)) != 900 || d.payloadSize(now.Add(hold)) != 1140 {
			t.Fatal("recovery", hold)
		}
		now = now.Add(hold + time.Second)
		d.feedback(now)
	}
	now = now.Add(6 * time.Minute)
	d.feedback(now)
	if d.payloadSize(now) != 1140 {
		t.Fatal("stale feedback")
	}
}

func TestFragmentDoesNotCancelOpeningRepair(t *testing.T) {
	_, v, _ := openingPair(t)
	start := time.Now()
	v.openingDeadline(start)
	stamp := start.Add(480*time.Millisecond).Sub(v.wire.origin).Microseconds() + 1
	v.wire.packet.Store(stamp)
	v.wire.lastPacket.Store(stamp)
	if d := v.openingDeadline(start.Add(500 * time.Millisecond)); d != 160*time.Millisecond || v.wire.refreshCount.Load() != 0 {
		t.Fatal("interrupted active picture", d)
	}
	v.openingDeadline(start.Add(670 * time.Millisecond))
	if v.wire.refreshCount.Load() != 1 {
		t.Fatal("no repair after partial picture")
	}

}
func TestThirdOpeningRecovery(t *testing.T) {
	host, v, _ := openingPair(t)
	for _, ms := range []int{650, 620, 680} {
		if _, err := v.ReadVideo(ms); err != nil || !host.TakeVideoRefresh() {
			t.Fatal("missing recovery", err, v.VideoDiagnostics())
		}
	}
	idr := []byte{0, 0, 0, 3, 0x65, 1, 2}
	if err := host.WriteVideo([]byte{9}, idr, 3000); err != nil {
		t.Fatal(err)
	}
	got, err := v.ReadVideo(500)
	if err != nil || len(got) < 5 || !bytes.Equal(got[5:], idr) {
		t.Fatal("failed recovery", err, got)
	}
}

func TestNetworkSwitchRefreshOnlyOnSilence(t *testing.T) {
	for _, ongoing := range []bool{false, true} {
		host, viewer, _ := openingPair(t)
		send := func(ts int64) {
			idr := binary.BigEndian.AppendUint32(nil, 2601)
			idr = append(idr, 0x65)
			idr = append(idr, bytes.Repeat([]byte{0xB1}, 2600)...)
			if err := host.WriteVideo([]byte{1}, idr, ts); err != nil {
				t.Fatal(err)
			}
			if data, e := viewer.ReadVideo(800); e != nil || len(data) < 5 {
				t.Fatal("frame", e)
			}
		}
		send(1000)
		base := viewer.wire.refreshCount.Load()
		viewer.NetworkChanged()
		viewer.NetworkChanged()
		if ongoing {
			send(4000)
		}
		time.Sleep(650 * time.Millisecond)
		want := uint32(1)
		if ongoing {
			want = 0
		}
		if v := viewer.wire.refreshCount.Load() - base; uint32(v) != want {
			t.Fatal(ongoing, v, want)
		}
	}
}
