package main

import (
	"context"
	"encoding/json"
	"sync/atomic"
	"testing"
	"time"
)

type stillFixture struct {
	testDesktop
	hook func()
}

func (d *stillFixture) openingStill() ([]byte, screenContext, string, error) {
	if d.hook != nil {
		d.hook()
	}
	b, c, n, e := d.capture()
	c.displayID = mainDisplay
	return b, c, n, e
}
func TestOpeningStillPolicies(t *testing.T) {
	d := &stillFixture{}
	h := newHost(d)
	m := mediaRequest{MediaWindow: mainDisplay, Selection: uuid(), OpeningStill: true}
	if !m.allowStill() {
		t.Fatal("disabled")
	}
	for _, id := range []string{"", "$display-2", "window/123"} {
		m.MediaWindow = id
		if m.allowStill() {
			t.Fatal(id)
		}
	}
	var started atomic.Bool
	get := func() []byte { return h.openingPreview(context.Background(), m.Selection, &started) }
	raw := get()
	var state struct {
		VideoSelection string
		Frame          struct{ JPEG []byte }
	}
	if len(raw) < 5 || string(raw[:4]) != "\x00SP1" || json.Unmarshal(raw[4:], &state) != nil || state.VideoSelection != m.Selection || string(state.Frame.JPEG) != "screen-bytes" {
		t.Fatal("invalid preview")
	}
	d.hook = func() { started.Store(true) }
	if get() != nil {
		t.Fatal("late")
	}
	started.Store(false)
	d.hook = func() { h.setAllowed(false) }
	if get() != nil {
		t.Fatal("revoked")
	}
}
func TestEncoderStability(t *testing.T) {
	var v encoderStability
	n := time.Now()
	if !v.change(true, false, n) || v.change(false, true, n) || v.change(true, true, n.Add(time.Second)) || v.change(false, true, n.Add(4*time.Second)) || !v.change(false, true, n.Add(8*time.Second)) {
		t.Fatal("loss hysteresis")
	}
}
