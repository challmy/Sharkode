package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"sharkode/peer"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

type fakeCable struct {
	closed       atomic.Bool
	received     atomic.Int32
	failed, busy bool
}

func (f *fakeCable) close()      { f.closed.Store(true) }
func (f *fakeCable) alive() bool { return !f.closed.Load() }
func (f *fakeCable) write(b []byte) skyWriteResult {
	if f.busy {
		return skyBusy
	}
	if len(b) != 640 || f.failed || !f.alive() {
		return skyFailed
	}
	f.received.Add(1)
	return skyQueued
}
func skyMsg(kind, id byte) []byte {
	b := append([]byte{kind}, bytes.Repeat([]byte{id}, 16)...)
	if kind == 8 {
		b = append(b, make([]byte, 640)...)
	}
	return b
}
func TestSkyCableName(t *testing.T) {
	if !isSkyCable("CABLE Input (VB-Audio Virtual Cable)"[:31]) {
		t.Fatal("WinMM name")
	}
	for _, s := range []string{"Speakers", "CABLE Output (VB-Audio Virtual Cable)", "CABLE Input (Headset)", "CABLE-A Input (VB-Audio Virtual Cable)"} {
		if isSkyCable(s) {
			t.Fatal(s)
		}
	}
}
func TestSkyLifecycle(t *testing.T) {
	g := new(skyGate)
	var sink *fakeCable
	watching := true
	r := skyReceiver{gate: g, watching: func() bool { return watching }, open: func(bool) (skyOutput, byte) { sink = &fakeCable{}; return sink, 0 }}
	now := time.Now()
	check := func(k, id, want byte) {
		t.Helper()
		got := r.packet(skyMsg(k, id), now)
		if want == 0 && got == nil {
			return
		}
		if !bytes.Equal(got, skyMsg(want, id)) {
			t.Fatalf("%d: %v want %d", k, got, want)
		}
	}
	check(1, 1, 4)
	g.set(true)
	check(10, 1, 11)
	if !sink.closed.Load() {
		t.Fatal("preflight retained device")
	}
	check(1, 2, 2)
	check(3, 1, 0)
	check(8, 1, 0)
	check(20, 2, 0)
	r.packet(skyMsg(8, 2)[:656], now)
	check(8, 2, 9)
	for i := 0; i < 7; i++ {
		check(8, 2, 0)
	}
	check(8, 2, 9)
	if sink.received.Load() != 9 {
		t.Fatal("unexpected PCM count")
	}
	g.set(false)
	g.set(true)
	check(8, 2, 0)
	if !sink.closed.Load() {
		t.Fatal("revoked lease")
	}
	check(1, 3, 2)
	now = now.Add(950 * time.Millisecond)
	check(8, 3, 9)
	now = now.Add(1501 * time.Millisecond)
	check(8, 3, 0)
	if !sink.closed.Load() {
		t.Fatal("timeout")
	}
	check(1, 4, 2)
	watching = false
	check(8, 4, 0)
	check(1, 5, 4)
	watching = true
	check(1, 6, 2)
	sink.failed = true
	check(8, 6, 5)
	check(1, 7, 2)
	check(12, 7, 0)
	if !sink.closed.Load() {
		t.Fatal("exit")
	}
	for _, code := range []byte{5, 6, 7} {
		r.open = func(bool) (skyOutput, byte) { return nil, code }
		check(10, 8, code)
	}
}
func TestSkyDirectDisplay(t *testing.T) {
	video, err := os.ReadFile("testdata/avc.flv")
	if err != nil {
		t.Fatal(err)
	}
	h := newHost(&switchTestDesktop{video: video})
	sink := new(fakeCable)
	h.sky.protect = nil
	h.sky.open = func(bool) (skyOutput, byte) { return sink, 0 }
	v, err := peer.NewLink("", "")
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	if err = v.EnableVideoReceiver(); err != nil {
		t.Fatal(err)
	}
	offer, err := v.Offer()
	if err != nil {
		t.Fatal(err)
	}
	s := new(peerSession)
	defer s.stop()
	args, _ := json.Marshal(object{"_0": uuid(), "_1": offer})
	reply := s.signal(context.Background(), h, "https://127.0.0.1", map[string]json.RawMessage{"peerOffer": args})
	state := reply["state"].(object)["_0"].(object)
	if state["remotePilot"] != true || state["remoteMicrophone"] != true || v.Accept(state["peerAnswer"].(string)) != nil || !v.Ready(5000) || v.OpenMic() != nil {
		t.Fatal("P2P handshake")
	}
	selectTarget := func(target string) {
		token := uuid()
		req, _ := json.Marshal(mediaRequest{MediaWindow: target, Selection: token})
		if err := v.Send(req); err != nil {
			t.Fatal(err)
		}
		deadline := time.Now().Add(4 * time.Second)
		for time.Now().Before(deadline) {
			b, err := v.ReadVideo(400)
			if err != nil {
				t.Fatal(err)
			}
			if bytes.Contains(b, []byte(token)) && v.MicReady() {
				return
			}
		}
		t.Fatal("no display", target)
	}
	send := func(k, want byte) {
		t.Helper()
		if err := v.SendMic(skyMsg(k, 1)); err != nil {
			t.Fatal(err)
		}
		if got, e := v.ReadMic(1500); e != nil || !bytes.Equal(got, skyMsg(want, 1)) {
			t.Fatalf("mic %d -> %v %v", k, got, e)
		}
	}
	selectTarget(mainDisplay)
	send(14, 17)
	send(15, 17)
	select {
	case <-skySetupRequests:
	default:
		t.Fatal("missing explicitly requested setup")
	}
	if h.sky.enabled() {
		t.Fatal("wizard granted audio access")
	}
	send(20, 25)
	h.sky.pilot.enable(pilotTestConfig(), "test")
	send(20, 21)
	send(31, 32)
	select {
	case <-skySetupRequests:
		t.Fatal("Pilot opened device setup")
	default:
	}
	send(1, 4)
	if err := v.SendMic(skyMsg(24, 1)); err != nil {
		t.Fatal(err)
	}
	send(1, 4)
	h.sky.set(true)
	send(1, 2)
	send(8, 9)
	selectTarget("ChatGPT")
	send(1, 4)
	if !sink.closed.Load() || sink.received.Load() != 1 {
		t.Fatal("switch did not close")
	}
	h.setAllowed(false)
	if h.sky.enabled() {
		t.Fatal("sharing paused")
	}
}

func TestSkyPanelPreflight(t *testing.T) {
	for _, tc := range []struct {
		name          string
		prepare       bool
		before, after skyWindows
		want          uintptr
		calls         int
	}{
		{"embedded sidebar unavailable", true, skyWindows{chat: 1}, skyWindows{chat: 1}, 1, 1},
		{"already open", true, skyWindows{chat: 1, sky: 2}, skyWindows{}, 2, 0},
		{"new panel", true, skyWindows{chat: 1}, skyWindows{sky: 3}, 3, 1},
		{"closed during launch", true, skyWindows{chat: 1}, skyWindows{}, 0, 1},
		{"missing app", true, skyWindows{}, skyWindows{}, 0, 0},
		{"press never relaunches", false, skyWindows{chat: 1}, skyWindows{}, 1, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			current := tc.before
			calls := 0
			got := skyOwner(tc.prepare, func() skyWindows { return current }, func(hwnd uintptr) {
				if hwnd == 0 || hwnd != tc.before.chat {
					t.Fatal(hwnd)
				}
				calls++
				current = tc.after
			})
			if got != tc.want || calls != tc.calls {
				t.Fatalf("owner=%d calls=%d", got, calls)
			}
		})
	}
	for _, title := range []string{"SkyDive", "Skydive — ChatGPT", " ChatGPT - SkyDive ", "SkyDive | ChatGPT"} {
		if !skyPanelTitle(title) {
			t.Error(title)
		}
	}
	for _, title := range []string{"Help with Skydive", "ChatGPT", "How to use Skydive - ChatGPT"} {
		if skyPanelTitle(title) {
			t.Error(title)
		}
	}
}

func TestSkyJitterAndSilence(t *testing.T) {
	g := new(skyGate)
	g.set(true)
	sink := new(fakeCable)
	r := skyReceiver{gate: g, watching: func() bool { return true }, open: func(bool) (skyOutput, byte) { return sink, 0 }}
	defer r.stop()
	now := time.Now()
	r.packet(skyMsg(1, 2), now)
	frame := skyMsg(8, 2)
	if got := r.packet(frame, now); !bytes.Equal(got, skyMsg(9, 2)) || !strings.Contains(g.audioStatus(now), "暂未检测到声音") {
		t.Fatal("silence not distinguished")
	}
	frame[18] = 128
	now = now.Add(20 * time.Millisecond)
	r.packet(frame, now)
	if !strings.Contains(g.audioStatus(now), "手机有声音") {
		t.Fatal("negative PCM peak missed")
	}
	for range 20 {
		sink.busy = true
		for range 12 {
			now = now.Add(15 * time.Millisecond)
			if got := r.packet(frame, now); got != nil || sink.closed.Load() {
				t.Fatal("transient full ring interrupted or acknowledged", got)
			}
		}
		sink.busy = false
		for range 8 {
			now = now.Add(20 * time.Millisecond)
			r.packet(frame, now)
		}
	}
	if sink.received.Load() != 162 || !strings.Contains(g.audioStatus(now), "积压") {
		t.Fatal("no recovery", sink.received.Load())
	}
	sink.busy = true
	now = now.Add(800 * time.Millisecond)
	if got := r.packet(frame, now); !bytes.Equal(got, skyMsg(5, 2)) || !sink.closed.Load() {
		t.Fatal("wedged output retained")
	}
	if !strings.Contains(g.audioStatus(now), "音频设备") || g.audioStatus(now.Add(4*time.Second)) != "" {
		t.Fatal("fault status")
	}
}

func TestSkyCaptureHints(t *testing.T) {
	for _, c := range []struct {
		cable skyCapture
		other bool
		want  string
	}{
		{skyUnknown, false, "无法确认麦克风"}, {skyIdle, false, "暂未检测到"}, {skyUnidentified, false, "无法确认是 ChatGPT"}, {skyUnidentified, true, "其他麦克风"}, {skyIdle, true, "其他麦克风"}, {skyChatCapture, false, "正在使用 CABLE Output"}, {skyChatCapture, true, "多个输入设备"},
	} {
		if msg := skyMicHint(c.cable, c.other); !strings.Contains(msg, c.want) {
			t.Fatal(msg)
		}
	}
}
