package main

import (
	"bytes"
	"testing"
	"time"
)

type testMic struct {
	silent, broken bool
	writes         int
}

func (m *testMic) muted() (bool, bool) { return m.silent, true }
func (m *testMic) setMuted(b bool) bool {
	m.writes++
	if m.broken {
		return false
	}
	m.silent = b
	return true
}
func TestSkyIsolation(t *testing.T) {
	cable, laptop, usb, headset := &testMic{}, &testMic{}, &testMic{silent: true}, &testMic{}
	devices := map[string]skyMic{"in": cable, "laptop": laptop, "usb": usb}
	s := skyIsolation{}
	if !s.protect(devices, "in") || !laptop.silent || !usb.silent || cable.silent {
		t.Fatal("isolation")
	}
	devices["headset"] = headset
	laptop.silent = false
	if !s.protect(devices, "in") || !headset.silent || !laptop.silent {
		t.Fatal("hotplug")
	}
	delete(devices, "laptop")
	s.restore(devices)
	if headset.silent || usb.writes != 0 || cable.writes != 0 || len(s) != 1 {
		t.Fatal("wrong endpoint restored")
	}
	devices["laptop"] = laptop
	s.restore(devices)
	if laptop.silent || len(s) != 0 {
		t.Fatal("did not restore")
	}
	if s.protect(devices, "missing") {
		t.Fatal("no cable")
	}
	cable.silent = true
	if s.protect(devices, "in") || !cable.silent || laptop.silent {
		t.Fatal("muted virtual mic")
	}
	cable.silent = false
	devices["fault"] = &testMic{broken: true}
	if s.protect(devices, "in") {
		t.Fatal("could not enforce mute")
	}
	s.restore(devices)
	if laptop.silent || headset.silent || !usb.silent {
		t.Fatal("rollback")
	}
}

type fakeGuard struct{ closed bool }

func (g *fakeGuard) alive() bool { return !g.closed }
func (g *fakeGuard) close()      { g.closed = true }
func TestSkyGuardLifecycle(t *testing.T) {
	g := new(skyGate)
	g.set(true)
	starts := 0
	var guard *fakeGuard
	g.protect = func() (skyProtection, byte) { starts++; guard = &fakeGuard{}; return guard, 0 }
	r := skyReceiver{gate: g, watching: func() bool { return true }, open: func(bool) (skyOutput, byte) {
		if guard == nil || guard.closed {
			t.Fatal("launch before guard")
		}
		return new(fakeCable), 0
	}}
	defer r.stop()
	now := time.Now()
	check := func(k, id, want byte) {
		t.Helper()
		got := r.packet(skyMsg(k, id), now)
		if want == 0 && got == nil {
			return
		}
		if !bytes.Equal(got, skyMsg(want, id)) {
			t.Fatalf("%d got %v", k, got)
		}
	}
	check(10, 1, 11)
	check(1, 2, 2)
	if starts != 1 || !g.protected.Load() {
		t.Fatal("gap between setup and start")
	}
	check(8, 2, 9)
	check(12, 1, 0)
	if !guard.closed || g.protected.Load() {
		t.Fatal("exit")
	}
	check(1, 3, 2)
	check(3, 3, 0)
	if !guard.closed {
		t.Fatal("stop")
	}
	check(10, 4, 11)
	r.packet(nil, time.Now().Add(3*time.Second))
	if !guard.closed {
		t.Fatal("abandoned setup")
	}
	check(1, 5, 2)
	g.set(false)
	r.packet(nil, now)
	if !guard.closed {
		t.Fatal("authorization revoked")
	}
	g.set(true)
	check(1, 6, 2)
	guard.closed = true
	check(8, 6, skyIsolationFailed)
	g.protect = func() (skyProtection, byte) { return nil, skyGuardTimeout }
	check(1, 7, skyGuardTimeout)
	if !g.lease.TryLock() {
		t.Fatal("lease leak")
	}
	g.lease.Unlock()
}

func TestSkyPreflightFaultsAndRetry(t *testing.T) {
	g := new(skyGate)
	g.set(true)
	r := skyReceiver{gate: g, watching: func() bool { return true }, open: func(bool) (skyOutput, byte) { t.Fatal("opened before isolation"); return nil, 0 }}
	for reason := skyGuardUnavailable; reason <= skyGuardTimeout; reason++ {
		g.protect = func() (skyProtection, byte) { return nil, reason }
		now := time.Now()
		if got := r.packet(skyMsg(10, reason), now); !bytes.Equal(got, skyMsg(reason, reason)) || g.audioStatus(now) == "" || r.prepared || g.protected.Load() {
			t.Fatal("lost guard fault", reason, got)
		}
	}
	n := 0
	if skyRetryScan(func() byte {
		n++
		if n == 1 {
			return skyIsolationFailed
		}
		return 0
	}) != 0 || n != 2 {
		t.Fatal("transient scan")
	}
	g.protect = func() (skyProtection, byte) { return &fakeGuard{}, 0 }
	r.open = func(bool) (skyOutput, byte) { return new(fakeCable), 0 }
	defer r.stop()
	if r.packet(skyMsg(10, 99), time.Now())[0] != 11 || g.protectionFailed.Load() != 0 {
		t.Fatal("stale failure blocked retry")
	}
}

func TestSkyGuardHandshake(t *testing.T) {
	for _, tc := range []struct {
		data  []byte
		code  byte
		stage string
	}{
		{nil, 50, "等待子进程握手"}, {[]byte{100, 101, 102}, 50, "初始化音频服务"}, {[]byte{100, 101, 102, 103, 104, 105, 106, 107, 1}, 1, "切换应用录音偏好"},
		{[]byte{100, 104, 51}, 51, "定位虚拟声卡"}, {[]byte{100, 255}, 50, "无效保护回执"},
	} {
		code, stage := readSkyGuard(bytes.NewReader(tc.data))
		if code != tc.code || stage != tc.stage {
			t.Fatal(tc, code, stage)
		}
	}
}
func TestSkyReadOnlyFallback(t *testing.T) {
	var passive skyIsolation
	cable, mic := &testMic{}, &testMic{}
	m := map[string]skyMic{"c": cable, "other": mic}
	if passive.checkDevices(m, "c") || mic.writes != 0 {
		t.Fatal("live mic")
	}
	mic.silent = true
	if !passive.checkDevices(m, "c") {
		t.Fatal("isolated input")
	}
	cable.silent = true
	if passive.checkDevices(m, "c") || cable.writes != 0 || mic.writes != 0 {
		t.Fatal("muted cable or write")
	}
}
