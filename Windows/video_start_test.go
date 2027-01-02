package main

import (
	"testing"
	"time"
)

func TestFirstCaptureBudget(t *testing.T) {
	for _, target := range []string{"window/123", mainDisplay} {
		for _, relay := range []bool{true, false} {
			mode := captureMode{dedup: relay}
			next, ok := mode.fallback(target, true)
			if !ok || !next.compat || next.dedup || captureStartup(target, false)+2*time.Second >= 5*time.Second {
				t.Fatal(target, mode, next)
			}
			if _, ok := next.fallback(target, true); ok {
				t.Fatal("unbounded retry")
			}
		}
	}
	for _, timeout := range []bool{true, false} {
		if _, ok := (captureMode{}).fallback("$display-2", timeout); ok {
			t.Fatal("named monitor escaped")
		}
	}
	if captureStartup("$display-2", false) >= 4*time.Second {
		t.Fatal("no compatible backup")
	}
	for _, compat := range []bool{false, true} {
		next, ok := (captureMode{compat: compat, dedup: true}).fallback("window/123", false)
		if !ok || next.compat != compat || next.dedup {
			t.Fatal("missing filter must keep source")
		}
	}
}
func TestFirstCaptureWatchdogRace(t *testing.T) {
	for i := 0; i < 1000; i++ {
		var s captureStart
		expired := make(chan bool, 1)
		go func() { expired <- s.expire() }()
		accepted := s.accept()
		if accepted == <-expired || s.accept() != accepted || s.expire() {
			t.Fatal("ambiguous first frame")
		}
	}
}

func TestCaptureHintBudget(t *testing.T) {
	var h captureHint
	now := time.Now()
	h.result(mainDisplay, true, now)
	if h.budget(mainDisplay, false, now) != 900*time.Millisecond || h.budget("window/8", false, now) != 2*time.Second || h.budget(mainDisplay, true, now) != 6*time.Second || h.budget(mainDisplay, false, now.Add(2*time.Minute)) != 2*time.Second {
		t.Fatal("hint scope or expiry")
	}
	h.result(mainDisplay, false, now)
	if h.budget(mainDisplay, false, now) != 2*time.Second {
		t.Fatal("native success should reset hint")
	}
}

func TestSilentWindowCompatibility(t *testing.T) {
	target := "123/ff"
	if captureStartup(target, false)+captureStartup(target, true)+1800*time.Millisecond >= 5*time.Second {
		t.Fatal("no time for a final same-window frame")
	}
	for _, id := range []string{mainDisplay, "$display-2", "", target} {
		for _, state := range []uint32{waitingForVideo, videoTimedOut, videoStarted} {
			for _, compat := range []bool{true, false} {
				if (captureMode{compat: compat}).tryPrintedStart(id, state) != (id == target && state != videoStarted && compat) {
					t.Fatal(id, state, compat)
				}
			}
		}
	}
}
