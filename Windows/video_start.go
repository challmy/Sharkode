package main

import (
	"sync"
	"sync/atomic"
	"time"
)

// Both mobile viewers stop waiting for an initial video frame after 5s.
// Reserve time for a second encoder process only for targets with a safe
// same-source GDI fallback. A named monitor must never switch to desktop.
func captureStartup(target string, compat bool) time.Duration {
	// A silent window still needs time for a verified PrintWindow frame.
	if compat && !isDisplay(target) {
		return 900 * time.Millisecond
	}
	if !compat && (target == mainDisplay || !isDisplay(target)) {
		return 2 * time.Second
	}
	if !compat {
		return 3800 * time.Millisecond
	}
	return 6 * time.Second
}

// Exactly one of the first validated frame and the startup watchdog wins.
// A late timer cannot tear down a stream that has already produced a frame.
type captureStart struct{ state atomic.Uint32 }

const (
	waitingForVideo uint32 = iota
	videoStarted
	videoTimedOut
)

func (s *captureStart) expire() bool {
	return s.state.CompareAndSwap(waitingForVideo, videoTimedOut)
}
func (s *captureStart) accept() bool {
	return s.state.Load() == videoStarted || s.state.CompareAndSwap(waitingForVideo, videoStarted)
}

type captureMode struct{ compat, dedup bool }

func (m captureMode) fallback(target string, timedOut bool) (captureMode, bool) {
	canSwitch := !m.compat && (target == mainDisplay || !isDisplay(target))
	// A missing filter fails immediately. For a hung source, don't restart
	// the same native capture and spend the remaining first-frame budget.
	if m.dedup && !timedOut {
		return captureMode{compat: m.compat}, true
	}
	if canSwitch {
		return captureMode{compat: true}, true
	}
	return captureMode{}, false
}

// Only remember a timeout if the same source subsequently delivered a
// compatibility frame. Always give native capture another chance.
type captureHint struct {
	sync.Mutex
	target string
	until  time.Time
}

var lastCapture captureHint

func (h *captureHint) result(target string, fallback bool, now time.Time) {
	h.Lock()
	defer h.Unlock()
	if fallback {
		h.target, h.until = target, now.Add(2*time.Minute)
	} else if h.target == target {
		h.target = ""
		h.until = time.Time{}
	}
}
func (h *captureHint) budget(target string, compat bool, now time.Time) time.Duration {
	normal := captureStartup(target, compat)
	h.Lock()
	defer h.Unlock()
	if normal == 2*time.Second && target == h.target && now.Before(h.until) {
		return 900 * time.Millisecond
	}
	return normal
}

// Exhaust the normal capture chain before trying a single same-window read.
// A missing frame is different from a black frame: the black detector has
// no samples and will never fire in this case.
func (m captureMode) tryPrintedStart(target string, state uint32) bool {
	return m.compat && !isDisplay(target) && target != "" && state != videoStarted
}
