package main

import (
	"errors"
	"strings"
	"testing"
	"time"
)

func TestSkyOwnerIdentity(t *testing.T) {
	for _, s := range []string{"0/1", "11/1", "1", "/2"} {
		if sameSkyProcess("1/a", s) {
			t.Fatal(s)
		}
	}
	if !sameSkyProcess("1/a", "1/b") || sameSkyProcess("0/a", "0/b") {
		t.Fatal("owner")
	}
}
func TestSkyClickSequence(t *testing.T) {
	for _, fail := range []uint32{0, 2, 4} {
		var events []uint32
		err := skyPanelClick(func(f uint32) error {
			events = append(events, f)
			if f == fail {
				return errors.New("blocked")
			}
			return nil
		}, func(d time.Duration) {
			if d < time.Second/30 || len(events) != 1 {
				t.Fatal("bad interval")
			}
		})
		if (fail != 0) != (err != nil) || events[0] != 2 || fail == 2 && len(events) != 1 || fail != 2 && (len(events) != 2 || events[1] != 4) {
			t.Fatal(events, err)
		}
	}
}
func TestSkySignalDiagnostics(t *testing.T) {
	g := new(skyGate)
	g.set(true)
	var sink *fakeCable
	r := skyReceiver{gate: g, watching: func() bool { return true }, open: func(bool) (skyOutput, byte) { sink = &fakeCable{}; return sink, 0 }}
	now := time.Now()
	r.packet(skyMsg(1, 1), now)
	r.packet(nil, now.Add(2*time.Second))
	if !strings.Contains(g.audioStatus(now.Add(time.Minute)), "没有收到手机音频帧") {
		t.Fatal("no frame")
	}
	r.packet(skyMsg(1, 2), now)
	r.packet(skyMsg(8, 2), now)
	if !strings.Contains(g.audioStatus(now), "暂未检测到声音") {
		t.Fatal("silence")
	}
	sink.close()
	r.packet(nil, now)
	if !strings.Contains(g.audioStatus(now.Add(time.Minute)), "窗口已关闭") || g.audioStatus(now.Add(3*time.Minute)) != "" {
		t.Fatal("lost owner")
	}
}
