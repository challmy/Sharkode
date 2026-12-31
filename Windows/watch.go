package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"strings"
	"time"
)

func agentName(app string) string {
	switch strings.ToLower(app) {
	case "opencode", "opencode-desktop", "opencode desktop":
		return "OpenCode"
	case "muse", "muse from meta", "metamuse", "meta muse":
		return "Muse"
	case "cursor":
		return "Cursor"
	case "antigravity", "anti gravity", "antigravity ide", "google antigravity":
		return "Antigravity"
	case "deepseek harness", "deepseek-harness", "deepseekharness":
		return "DeepSeek Harness"
	}
	return ""
}

func officeClient(app string) bool {
	switch strings.ToLower(app) {
	case "workbuddy", "豆包工作", "豆包", "doubao", "doubao work", "doubaowork", "千问办公", "qwen work", "qwenwork", "qwenworkcn":
		return true
	}
	return false
}

func watchKey(id, app, title string) string {
	switch strings.ToLower(app) {
	case "codex", "chatgpt", "claude", "code", "cherry studio", "cherry-studio", "windsurf", "trae", "trae cn", "opencode", "openclaw":
	default:
		if !officeClient(app) && agentName(app) == "" {
			return ""
		}
	}
	if strings.EqualFold(app, "codex") {
		// The same PID/HWND hosts multiple conversations with different titles.
		title = "Codex"
	} else if strings.EqualFold(app, "ChatGPT") {
		// A first reply renames the chat without changing its PID/HWND.
		title = "ChatGPT"
	} else if agentName(app) == "Muse" {
		title = "Muse"
	} else if agentName(app) == "Antigravity" {
		title = "Antigravity"
	}
	s := sha256.Sum256([]byte(id + "\x00" + strings.ToLower(app) + "\x00" + title))
	return hex.EncodeToString(s[:16])
}

type watchReader interface {
	watchState(context.Context, string, string) string
	watchSource(string, string) string
}
type watchProgress struct {
	running bool
	last    string
	idle    int
	pending map[string]string
}

func (w *watchProgress) observe(s string) string {
	if s == "idle" {
		w.idle++
		if w.idle >= 2 && w.running {
			w.running = false
			w.last = s
			return "turn_finished"
		}
		return ""
	}
	w.idle = 0
	if s == "" {
		return ""
	}
	if s == "failed" {
		wasRunning := w.running
		w.running = false
		w.last = s
		if wasRunning {
			return "turn_failed"
		}
		return ""
	}
	w.running = true
	old := w.last
	w.last = s
	if (s == "running" || s == "input_required" || s == "approval") && old != s {
		return s
	}
	return ""
}
func (p profile) watchLoop(ctx context.Context, reader watchReader) {
	base := "watch/" + strings.ToLower(p.Device) + "/"
	states := map[string]*watchProgress{}
	for ctx.Err() == nil {
		raw, err := p.postContext(ctx, base+"windows", nil)
		var list map[string]string
		if err == nil && json.Unmarshal(raw, &list) == nil {
			for k := range states {
				if _, ok := list[k]; !ok {
					delete(states, k)
				}
			}
			for k, id := range list {
				if ctx.Err() != nil {
					return
				}
				if len(k) != 32 {
					continue
				}
				w := states[k]
				if w == nil {
					w = &watchProgress{}
					states[k] = w
				}
				if w.pending == nil {
					kind := w.observe(reader.watchState(ctx, id, k))
					if kind != "" {
						w.pending = map[string]string{"id": strings.ReplaceAll(uuid(), "-", ""), "kind": kind, "source": reader.watchSource(id, k)}
					}
				}
				if w.pending != nil {
					if _, e := p.postContext(ctx, base+k+"/event", w.pending); e == nil || w.pending["kind"] == "running" {
						w.pending = nil
					}
				}
			}
		}
		delay := 5 * time.Second
		if len(list) > 0 {
			delay = 2 * time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
	}
}
