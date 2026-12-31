package main

import (
	"context"
	"errors"
	"testing"
)

func TestExtendedDisplays(t *testing.T) {
	portrait := monitor{17, "$display-1", false, 1920, 0, 1080, 1920}
	primary := monitor{34, "$display-2", true, 0, 0, 1920, 1080}
	for _, screens := range [][]monitor{{portrait, primary}, {primary, portrait}} {
		m, e := selectMonitor(screens, mainDisplay)
		if e != nil || m != primary || m.source() != "hmonitor=34" {
			t.Fatal(m, e)
		}
		m, e = selectMonitor(screens, portrait.target().ID)
		if e != nil || m != portrait || m.target().Title != "1080 × 1920" {
			t.Fatal(m, e)
		}
	}
	if _, err := selectMonitor([]monitor{primary}, portrait.id); err == nil {
		t.Fatal("disconnected display substituted")
	}
	portrait.left = -1080
	m, _ := selectMonitor([]monitor{portrait, primary}, portrait.id)
	if m.left != -1080 {
		t.Fatal("lost negative origin")
	}
}

func TestRelativePoint(t *testing.T) {
	b := screenContext{left: -1080, top: -740, width: 1080, height: 1920}
	for _, p := range []struct {
		x, y   float64
		px, py int
	}{{0, 0, -1080, -740}, {1, 1, -1, 1179}, {0.5, 0.5, -541, 219}} {
		if x, y := relativePoint(b, p.x, p.y); x != p.px || y != p.py {
			t.Fatal(x, y)
		}
	}
}

func TestLidHandoff(t *testing.T) {
	for _, target := range []string{mainDisplay, "$display-1", "app/1"} {
		calls := 0
		err := followCapture(context.Background(), target, func() error {
			calls++
			if calls == 1 {
				return errDisplayTransition
			}
			return nil
		})
		if target == mainDisplay {
			if err != nil || calls != 2 {
				t.Fatal("primary did not resume")
			}
		} else if calls != 1 || err != errDisplayTransition {
			t.Fatal("target expanded")
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	if followCapture(ctx, mainDisplay, func() error { cancel(); return errDisplayTransition }) != context.Canceled {
		t.Fatal("cancellation")
	}
	denial := errors.New("locked")
	if followCapture(context.Background(), mainDisplay, func() error { return denial }) != denial {
		t.Fatal("access denied")
	}
}

func TestPrimaryGrab(t *testing.T) {
	m := monitor{42, "$display-1", true, 0, 0, 1920, 1080}
	if args, ok := primaryGrab(mainDisplay, m); !ok || args[9] != "1920x1080" {
		t.Fatal(args)
	}
	for _, key := range []string{"app/abc", m.id, ""} {
		if _, ok := primaryGrab(key, m); ok {
			t.Fatal(key)
		}
	}
	m.left = -800
	if _, ok := primaryGrab(mainDisplay, m); ok {
		t.Fatal("secondary desktop")
	}
}

func TestWindowResizeRecovery(t *testing.T) {
	for _, tc := range []struct {
		target string
		fail   error
		max    int
	}{
		{"13/abc", errWindowResize, 3}, {mainDisplay, errWindowResize, 1}, {"$display-1", errWindowResize, 1}, {"13/abc", errors.New("closed"), 1},
	} {
		n := 0
		err := followCapture(context.Background(), tc.target, func() error { n++; return tc.fail })
		if n != tc.max || err != tc.fail {
			t.Fatal(tc, n, err)
		}
	}
	n := 0
	if err := followCapture(context.Background(), "13/abc", func() error {
		n++
		if n == 1 {
			return errWindowResize
		}
		return nil
	}); err != nil || n != 2 {
		t.Fatal(n, err)
	}
}
