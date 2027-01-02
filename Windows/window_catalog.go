package main

import "strings"

type windowListMode uint8

const (
	// Canvas, Pilot and direct activation keep the original discovery rules.
	allWindows windowListMode = iota
	basicWindows
	smartWindows
)

// Discovery can include minimized windows. Capture and input still require
// a fresh, visible, non-minimized windowGeometry for the same PID and HWND.
type catalogWindow struct {
	visible, minimized, bounds, owned, large bool
	cloaked                                  bool
	style, extended                          uint32
	title, class                             string
}

func (w catalogWindow) selectable(mode windowListMode) bool {
	if !w.visible || (!w.minimized && !w.bounds) {
		return false
	}
	titled := strings.TrimSpace(w.title) != ""
	if titled && mode == allWindows {
		return true
	}
	switch w.class {
	case "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd":
		return false
	}
	if titled && (mode != smartWindows || w.minimized) {
		return true
	}
	const (
		tool       = 0x80
		noActivate = 0x08000000
		appWindow  = 0x40000
		child      = 0x40000000
		caption    = 0x00c00000
		thickFrame = 0x40000
	)
	if (mode == smartWindows && !w.minimized && w.cloaked) || w.extended&noActivate != 0 || w.style&child != 0 {
		return false
	}
	switch w.class {
	case "#32768", "tooltips_class32":
		return false
	}
	// An interactive standard dialog can also carry WS_EX_TOOLWINDOW.
	if titled {
		return w.class == "#32770" || w.extended&tool == 0
	}
	if w.extended&tool != 0 {
		return false
	}
	// Untitled top-level apps may draw their own frame.
	return w.extended&appWindow != 0 || !w.owned && (w.style&caption == caption || w.style&thickFrame != 0 || w.large && w.style&0x80000000 != 0)
}
