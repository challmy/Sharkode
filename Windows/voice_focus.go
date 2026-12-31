package main

import "errors"

type voiceFocus int

const (
	keepFocus voiceFocus = iota
	focusGeneric
	focusAgent
	focusMuse
)

// A verified click identifies the window, but an Electron renderer can keep
// its HWND while replacing the editor or moving focus to a search field.
func planVoiceFocus(ctx screenContext, app string, automatic bool, tappedTitle string) (voiceFocus, error) {
	if ctx.pinned != "" && agentName(app) == "Antigravity" {
		if !automatic && tappedTitle != ctx.title {
			return keepFocus, errors.New("Antigravity 对话已变化，请重新点选消息框。")
		}
		return focusAgent, nil
	}
	if automatic && ctx.pinned != "" && agentName(app) == "Muse" {
		return focusMuse, nil
	}
	if automatic {
		return focusGeneric, nil
	}
	return keepFocus, nil
}

// Request foreground only for explicit selection/input. If another app
// intervenes, never fight it or retry a keystroke.
func confirmForeground(target uintptr, observe func() uintptr, valid func() bool, request func(), pause func(), retry bool) bool {
	if target == 0 || !valid() {
		return false
	}
	prior := observe()
	if prior == target {
		return true
	}
	request()
	for tick := 1; tick <= 24; tick++ {
		pause()
		top := observe()
		if top == target {
			return valid()
		}
		if top != 0 && top != prior {
			return false
		}
		if tick == 10 {
			if !retry || !valid() {
				return false
			}
			if top != 0 && top == prior {
				request()
			}
		}
	}
	return false
}
