package main

import (
	"context"
	"errors"
	"strings"
	"time"
	"unicode"
)

// Session-only references. No screenshots, input values or full control lists.
type pilotReference struct {
	Window string
	Seen   string
}

func (m *pilotMarks) rememberSeen(window, text string) {
	if m == nil || window == "" || len(text) > 256 || strings.TrimSpace(text) == "" {
		return
	}
	ref := pilotReference{window, text}
	for i, v := range m.refs {
		if v == ref {
			m.refs = append(m.refs[:i], m.refs[i+1:]...)
			break
		}
	}
	m.refs = append(m.refs, ref)
	if len(m.refs) > 6 {
		m.refs = m.refs[len(m.refs)-6:]
	}
}

type pilotFieldWriter interface {
	writeEmpty(context.Context, pilotScene, pilotControl, string) error
}

var pilotNoField = errors.New("未确认唯一的空输入框，没有输入。")
var pilotPartial = errors.New("输入期间窗口或焦点发生变化，部分文字可能已写入，请核对后继续。")

func pilotFill(ctx context.Context, d pilotDesktop, sc pilotScene, a pilotAction) error {
	w, ok := d.(pilotFieldWriter)
	c, n := pilotLocate(sc.Controls, a.Target)
	if !ok || n != 1 || c.role != "ControlType.Edit" || !pilotShortText(a.Text) {
		return pilotNoField
	}
	if err := d.act(ctx, sc, pilotAction{Tool: "activate", Target: a.Target}); err != nil {
		return err
	}
	// The click may have opened a different window. Never replay it.
	if !pilotPause(ctx, 120*time.Millisecond) {
		return context.Canceled
	}
	fresh, err := d.observe(ctx, sc.Screen, false)
	if err != nil {
		return err
	}
	matched, count := pilotLocate(fresh.Controls, a.Target)
	if count != 1 || matched != c || fresh.Foreground == "" || fresh.Foreground != sc.Foreground || fresh.Screen != sc.Screen || fresh.focus == 0 {
		return pilotNoField
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return w.writeEmpty(ctx, fresh, c, a.Text)
}

func pilotShortText(s string) bool {
	return strings.TrimSpace(s) != "" && len(s) <= 1024 && strings.IndexFunc(s, unicode.IsControl) < 0
}
func pilotPause(ctx context.Context, d time.Duration) bool {
	select {
	case <-ctx.Done():
		return false
	case <-time.After(d):
		return ctx.Err() == nil
	}
}

// Poll only observations, never the action. A change of foreground invalidates
// the requested evidence rather than accepting a matching background window.
func pilotVerify(ctx context.Context, d pilotDesktop, screen, window, target string) (string, bool) {
	for _, delay := range []time.Duration{120, 300, 550} {
		if !pilotPause(ctx, delay*time.Millisecond) {
			break
		}
		s, err := d.observe(ctx, screen, false)
		if err != nil || ctx.Err() != nil || s.Foreground == "" || window != "" && window != s.Foreground {
			break
		}
		window = s.Foreground
		if _, ok := pilotCheck(s.Controls, target); ok {
			return window, true
		}
	}
	return "", false
}
