package main

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

const mainDisplay = "$main-display"

type monitor struct {
	handle                   uintptr
	id                       string
	primary                  bool
	left, top, width, height int
}

func isDisplay(id string) bool { return id == mainDisplay || strings.HasPrefix(id, "$display-") }

func selectMonitor(all []monitor, id string) (monitor, error) {
	for _, m := range all {
		if (id == mainDisplay && m.primary || id == m.id && id != "") && m.width > 0 && m.height > 0 && m.handle != 0 {
			return m, nil
		}
	}
	return monitor{}, errors.New("显示器已断开，请刷新窗口列表并重新选择。")
}

func (m monitor) target() windowTarget {
	return windowTarget{ID: m.id, App: "显示器 " + strings.TrimPrefix(m.id, "$display-"), Title: fmt.Sprintf("%d × %d", m.width, m.height)}
}
func (m monitor) source() string { return fmt.Sprintf("hmonitor=%d", m.handle) }

// A deliberate main-screen selection follows the system primary after a
// lid transition. A named monitor or a window must never expand to desktop.
var errDisplayTransition = errors.New("主显示器正在切换")

var errWindowResize = errors.New("窗口发生变化，请等待下一帧。")

// Reopen the same validated target after resize, never substitute a display.
func followCapture(ctx context.Context, target string, capture func() error) error {
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		err := capture()
		resize := target != "" && !isDisplay(target) && errors.Is(err, errWindowResize) && attempt < 2
		primary := target == mainDisplay && errors.Is(err, errDisplayTransition) && attempt < 8
		if !resize && !primary {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func primaryGrab(target string, m monitor) ([]string, bool) {
	if target != mainDisplay || !m.primary || m.handle == 0 || m.width < 2 || m.height < 2 || m.left != 0 || m.top != 0 {
		return nil, false
	}
	return []string{"-f", "gdigrab", "-framerate", "30", "-offset_x", "0", "-offset_y", "0", "-video_size", fmt.Sprintf("%dx%d", m.width, m.height), "-i", "desktop"}, true
}
