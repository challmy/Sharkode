package main

import (
	"encoding/json"
	"testing"
	"time"
)

func TestVoiceFocusRouting(t *testing.T) {
	for _, tc := range []struct {
		app, window, previous string
		auto                  bool
		want                  voiceFocus
		reject                bool
	}{
		{"Antigravity", "42/a1", "", true, focusAgent, false},
		{"GOOGLE ANTIGRAVITY", "42/a1", "Chat", false, focusAgent, false},
		{"Antigravity IDE", "42/a1", "Previous chat", false, keepFocus, true},
		{"Antigravity", "", "", false, keepFocus, false},
		{"Antigravity Helper", "42/a1", "", true, focusGeneric, false},
		{"Code", "42/a1", "Chat", false, keepFocus, false},
		{"Muse", "42/a1", "", true, focusMuse, false},
		{"Muse from Meta", "42/a1", "Chat", false, keepFocus, false},
		{"MuseScore", "42/a1", "", true, focusGeneric, false},
		{"Muse", "", "", true, focusGeneric, false},
		{"Cursor", "42/a1", "", true, focusGeneric, false},
	} {
		got, err := planVoiceFocus(screenContext{pinned: tc.window, title: "Chat"}, tc.app, tc.auto, tc.previous)
		if got != tc.want || (err != nil) != tc.reject {
			t.Errorf("%+v: mode %d error %v", tc, got, err)
		}
	}
}

func TestExpiredVoiceTapDoesNotRequestAutomaticFocus(t *testing.T) {
	d := &testDesktop{}
	h := newHost(d)
	id := uuid()
	h.frames[id] = screenContext{pinned: "42/a1", title: "Chat", at: time.Now()}
	h.focusID, h.focusWindow = uuid(), "42/a1"
	for _, focus := range []string{uuid(), h.focusID} {
		if focus == h.focusID {
			h.focusWindow = "42/a2"
		}
		req, err := json.Marshal(object{"_0": object{
			"id": uuid(), "instance": h.instance, "frame": id, "focus": focus,
			"gesture": object{"type": object{"_0": "test", "_1": true}},
		}})
		if err != nil {
			t.Fatal(err)
		}
		if got := h.handle(map[string]json.RawMessage{"control": req}); got["rejected"] == nil || d.calls != 0 {
			t.Fatalf("stale focus reached desktop: %v", got)
		}
	}
}

func TestConfirmForeground(t *testing.T) {
	for _, tc := range []struct {
		name                     string
		start, after             uintptr
		activateAt, invalidateAt int
		retry, want              bool
		calls                    int
	}{
		{"already", 2, 2, 0, 0, true, true, 0},
		{"slow", 1, 1, 15, 0, true, true, 2},
		{"refused", 1, 1, 0, 0, true, false, 2},
		{"dialog", 1, 3, 0, 0, true, false, 1},
		{"changed", 1, 1, 0, 10, true, false, 1},
		{"invalid on arrival", 1, 1, 6, 6, true, false, 1},
		{"click", 1, 1, 15, 0, false, false, 1},
	} {
		tick, n := 0, 0
		ok := confirmForeground(2, func() uintptr {
			if tick == 0 {
				return tc.start
			}
			if tick == tc.activateAt {
				return 2
			}
			return tc.after
		}, func() bool { return tc.invalidateAt == 0 || tick < tc.invalidateAt }, func() { n++ }, func() { tick++ }, tc.retry)
		if ok != tc.want || n != tc.calls {
			t.Errorf("%s got %v calls=%d", tc.name, ok, n)
		}
	}
}
